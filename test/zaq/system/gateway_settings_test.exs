defmodule Zaq.System.GatewaySettingsTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.System
  alias Zaq.System.{Config, SecretConfig}

  defmodule CryptoConfig do
    def get(:zaq, SecretConfig, _default), do: [encryption_key: :binary.copy(<<42>>, 32)]
  end

  defmodule MissingCryptoConfig do
    def get(:zaq, SecretConfig, _default), do: []
  end

  @crypto [config: CryptoConfig]
  @missing_crypto [config: MissingCryptoConfig]

  test "absence, create-only and compare-and-swap have distinct outcomes" do
    assert {:ok, %{found: false}} = Config.read_gateway_setting("state")
    assert {:ok, 1} = Config.write_gateway_setting("state", "", false, 0)
    assert {:error, :revision_conflict} = Config.write_gateway_setting("state", "wrong", true, 0)
    assert {:ok, 2} = Config.write_gateway_setting("state", "next", true, 1, @crypto)
    assert {:error, :revision_conflict} = Config.write_gateway_setting("state", "stale", false, 1)

    assert {:ok, %{found: true, value: "next", encrypted: true, revision: 2}} =
             Config.read_gateway_setting("state", @crypto)
  end

  property "clear and encrypted writes preserve exact JSON-safe strings" do
    check all(
            value <- string(:utf8, max_length: 128),
            encrypted <- boolean(),
            max_runs: 20
          ) do
      key = "test-" <> Ecto.UUID.generate()
      assert {:ok, 1} = Config.write_gateway_setting(key, value, encrypted, 0, @crypto)

      assert {:ok, %{value: ^value, encrypted: ^encrypted, revision: 1}} =
               Config.read_gateway_setting(key, @crypto)
    end
  end

  test "reserved records are confidential and crypto failures do not replace them" do
    reserved_key = Config.gateway_state_key()
    value = "secret-opaque-value"
    telemetry_id = make_ref()
    test_pid = self()

    :telemetry.attach(
      telemetry_id,
      [:zaq, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == test_pid, do: send(test_pid, {:query, metadata})
      end,
      nil
    )

    try do
      assert {:ok, 1} = Config.write_gateway_setting("identity", value, true, 0, @crypto)

      assert {:error, :missing_encryption_key} =
               Config.read_gateway_setting("identity", @missing_crypto)

      assert {:error, :missing_encryption_key} =
               Config.write_gateway_setting("identity", "replacement", true, 1, @missing_crypto)
    after
      :telemetry.detach(telemetry_id)
    end

    refute_receive {:query, %{source: "system_configs"}}
    assert %{value: stored} = Repo.get_by!(Config, key: reserved_key)
    refute stored =~ value
    assert nil == System.get_config(reserved_key)
    assert {:error, :reserved_config_key} = System.set_config(reserved_key, "overwrite")

    assert {:ok, %{value: ^value, revision: 1}} = Config.read_gateway_setting("identity", @crypto)

    record = Repo.get_by!(Config, key: reserved_key)
    corrupt = put_in(Jason.decode!(stored), ["identity", "value"], value)
    Repo.update!(Config.changeset(record, %{value: Jason.encode!(corrupt)}))
    assert {:error, :invalid_ciphertext} = Config.read_gateway_setting("identity", @crypto)
  end

  test "invalid keys, oversized strings and missing revisions leave no state" do
    assert {:error, :invalid_key} = Config.read_gateway_setting("../other")
    assert {:error, :invalid_setting} = Config.write_gateway_setting("state", "value", nil, 0)
    assert {:error, :invalid_setting} = Config.write_gateway_setting("state", "value", false, nil)

    assert {:error, :invalid_setting} =
             Config.write_gateway_setting("state", String.duplicate("x", 131_072), false, 0)

    assert {:ok, %{found: false}} = Config.read_gateway_setting("state")
  end

  test "only one concurrent creation and one concurrent replacement can commit" do
    reserved_key = Config.gateway_state_key()
    assert Sandbox.unboxed_run(Repo, fn -> Repo.get_by(Config, key: reserved_key) end) == nil

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        from(config in Config, where: config.key == ^reserved_key) |> Repo.delete_all()
      end)
    end)

    for expected_revision <- [0, 1] do
      parent = self()

      tasks =
        for value <- ["one", "two"] do
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              send(parent, {:ready, self()})

              receive do
                :write ->
                  Config.write_gateway_setting("identity", value, false, expected_revision)
              end
            end)
          end)
        end

      peers =
        Enum.map(tasks, fn task ->
          pid = task.pid
          assert_receive {:ready, ^pid}, 3_000
          pid
        end)

      Enum.each(peers, &send(&1, :write))

      assert Enum.sort(Task.await_many(tasks)) == [
               {:error, :revision_conflict},
               {:ok, expected_revision + 1}
             ]
    end
  end
end
