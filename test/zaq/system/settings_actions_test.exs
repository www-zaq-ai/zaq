defmodule Zaq.System.SettingsActionsTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.System, as: Settings
  alias Zaq.System.Actions.{ReadSetting, WriteSetting}
  alias Zaq.System.SecretConfig

  @context %{settings_prefix: "system.settings_action_test."}

  property "clear and encrypted settings preserve strings exactly" do
    check all(
            value <- string(:utf8, max_length: 128),
            encrypted <- boolean(),
            max_runs: 20
          ) do
      # PostgreSQL text cannot store NUL; encryption can preserve it in the plaintext.
      value = if encrypted, do: value, else: String.replace(value, <<0>>, "")
      key = "test-" <> Ecto.UUID.generate()
      assert {:ok, %{}} = write(key, value, encrypted)
      assert {:ok, %{found: true, value: ^value}} = read(key, encrypted)
    end
  end

  test "an empty value is present and an ordinary upsert replaces it" do
    assert {:ok, %{found: false}} = read("empty", true)
    assert {:ok, %{}} = write("empty", "", false)
    assert {:ok, %{found: true, value: ""}} = read("empty", false)

    assert {:ok, %{}} = write("empty", "last value", false)
    assert {:ok, %{found: true, value: "last value"}} = read("empty", false)
    assert Settings.get_config(@context.settings_prefix <> "empty") == "last value"
  end

  test "settings Actions do not emit their query parameters to Repo telemetry" do
    telemetry_id = make_ref()
    test_pid = self()

    :telemetry.attach(
      telemetry_id,
      [:zaq, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == test_pid, do: send(test_pid, {:settings_query, metadata.source})
      end,
      nil
    )

    try do
      assert {:ok, %{}} = write("confidential", "opaque-value", false)
      assert {:ok, %{found: true, value: "opaque-value"}} = read("confidential", false)
    after
      :telemetry.detach(telemetry_id)
    end

    refute_received {:settings_query, "system_configs"}
  end

  test "decryption is strict; unavailable crypto does not replace the stored value" do
    value = "secret-opaque-value"
    key = @context.settings_prefix <> "secret"
    assert {:ok, %{}} = write("secret", value, true)
    assert stored = Settings.get_config(key)
    refute stored =~ value
    assert {:ok, %{found: true, value: ^stored}} = read("secret", false)
    assert {:ok, %{found: true, value: ^value}} = read("secret", true)

    crypto_config = Application.fetch_env!(:zaq, SecretConfig)
    Application.put_env(:zaq, SecretConfig, [])
    on_exit(fn -> Application.put_env(:zaq, SecretConfig, crypto_config) end)

    assert {:error, _} = read("secret", true)
    assert {:error, _} = write("secret", "replacement", true)
    assert {:ok, %{found: true, value: ^stored}} = read("secret", false)

    Application.put_env(:zaq, SecretConfig, crypto_config)
    assert {:ok, _} = Settings.set_config(key, "enc:corrupt")
    assert {:error, _} = read("secret", true)
    assert {:ok, %{}} = write("secret", value, false)
    assert {:error, _} = read("secret", true)
    assert {:error, _} = write("secret", "raw\0null", false)
    assert {:ok, %{found: true, value: ^value}} = read("secret", false)
  end

  defp read(key, decrypt) do
    ActionContract.execute(ReadSetting, %{key: key, decrypt: decrypt}, @context,
      max_retries: 0,
      timeout: 0
    )
  end

  defp write(key, value, encrypted) do
    ActionContract.execute(
      WriteSetting,
      %{key: key, value: value, encrypted: encrypted},
      @context,
      max_retries: 0,
      timeout: 0
    )
  end
end
