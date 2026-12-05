defmodule Zaq.System.EnrollmentStateTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Ecto.Adapters.SQL
  alias Zaq.Repo
  alias Zaq.System.{EnrollmentState, SecretConfig}

  test "activation and all writes share an advancing revision" do
    assert {:error, :profile_inactive} = EnrollmentState.read(:legacy)
    assert :ok = EnrollmentState.activate(:fresh, :protected)
    assert {:ok, %{found: false}} = EnrollmentState.read(:protected)
    assert {:ok, %{revision: "1"}} = EnrollmentState.compare_and_write(nil, "{}", :protected)
    assert {:ok, %{revision: "2"}} = EnrollmentState.compare_and_write("1", "{}", :protected)

    assert {:error, :revision_conflict} =
             EnrollmentState.compare_and_write("1", ~s({"stale":true}), :protected)

    assert {:error, :revision_conflict} =
             EnrollmentState.compare_and_write(nil, ~s({"other":true}), :protected)

    assert {:ok, %{found: true, revision: "2", state: "{}"}} =
             EnrollmentState.read(:protected)

    assert {:error, :unavailable} = EnrollmentState.read(:blocked)
    assert {:error, :unavailable} = EnrollmentState.read(:legacy)
  end

  test "competing initializers cannot both create state" do
    assert :ok = EnrollmentState.activate(:fresh, :protected)
    owner = self()

    workers =
      for state <- [~s({"attempt":"first"}), ~s({"attempt":"second"})] do
        Task.async(fn ->
          send(owner, {:ready, self()})

          receive do
            :initialize -> {state, EnrollmentState.compare_and_write(nil, state, :protected)}
          end
        end)
      end

    for %Task{pid: pid} <- workers, do: assert_receive({:ready, ^pid})
    for %Task{pid: pid} <- workers, do: send(pid, :initialize)

    results = Task.await_many(workers)
    assert [{winner, {:ok, %{revision: "1"}}}] = Enum.filter(results, &match?({_, {:ok, _}}, &1))

    assert [{_, {:error, :revision_conflict}}] =
             Enum.filter(results, &match?({_, {:error, _}}, &1))

    assert {:ok, %{found: true, revision: "1", state: ^winner}} = EnrollmentState.read(:protected)
  end

  test "cutover transfers exact legacy bytes and reserves the old setting" do
    key = "system.extension.gateway_state.portal_enrollment_v1"
    state = ~s({"version":1, "phase":"outcome_unknown"})
    assert {:ok, ciphertext} = SecretConfig.encrypt(state)
    assert {:ok, _} = Zaq.System.set_config(key, ciphertext)
    assert {:error, :legacy_state_present} = EnrollmentState.activate(:fresh, :protected)
    assert :ok = EnrollmentState.activate(:migrate, :protected)
    assert {:ok, %{found: true, revision: "1", state: ^state}} = EnrollmentState.read(:protected)
    refute Zaq.System.get_config(key)

    assert {:error, :unavailable} = EnrollmentState.with_legacy_access(key, fn -> :bypass end)

    assert {:error, %Postgrex.Error{postgres: %{code: :raise_exception}}} =
             SQL.query(
               Repo,
               "INSERT INTO system_configs (key, value, inserted_at, updated_at) VALUES ($1, $2, now(), now())",
               [key, ciphertext],
               mode: :savepoint,
               log: false
             )

    assert {:ok, %{found: true, revision: "1", state: ^state}} = EnrollmentState.read(:protected)
  end

  test "a missing or unauthenticated control row is never an empty protected profile" do
    import Ecto.Query

    assert :ok = EnrollmentState.activate(:fresh, :protected)
    {1, _} = Repo.update_all(EnrollmentState, set: [sealed_state: "untrusted"])
    assert {:error, :unavailable} = EnrollmentState.read(:protected)
    assert {:error, :unavailable} = EnrollmentState.compare_and_write(nil, "{}", :protected)
    {1, _} = Repo.delete_all(from r in EnrollmentState, where: r.id == 1)
    assert {:error, :unavailable} = EnrollmentState.read(:protected)
    assert {:error, :unavailable} = EnrollmentState.compare_and_write(nil, "{}", :protected)
  end

  test "rejects states that cannot fit a protected read reply after JSON escaping" do
    assert :ok = EnrollmentState.activate(:fresh, :protected)
    state = :binary.copy(<<0>>, 49_152)
    assert {:error, :invalid_argument} = EnrollmentState.compare_and_write(nil, state, :protected)
    assert {:ok, %{found: false}} = EnrollmentState.read(:protected)
  end

  property "revision tokens with a leading zero never match a valid revision" do
    assert :ok = EnrollmentState.activate(:fresh, :protected)
    assert {:ok, %{revision: "1"}} = EnrollmentState.compare_and_write(nil, "{}", :protected)

    check all(revision <- positive_integer()) do
      assert {:error, :invalid_argument} =
               EnrollmentState.compare_and_write("0#{revision}", "changed", :protected)
    end

    assert {:ok, %{revision: "1", state: "{}"}} = EnrollmentState.read(:protected)
  end
end
