defmodule Zaq.Engine.Connect.CredentialRecordsConcurrencyTest do
  use ExUnit.Case, async: false

  import Zaq.CredentialDocumentFixtures, only: [credential_document_fixture: 0, document: 3]

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Engine.Connect
  alias Zaq.Repo
  alias Zaq.TestSupport.{CredentialCleanup, PostgresLocks}

  setup do
    binding = Sandbox.unboxed_run(Repo, &credential_document_fixture/0)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> CredentialCleanup.delete_connector_document(binding) end)
    end)

    %{binding: binding}
  end

  test "independent writers and snapshot reads complete while another record is uncommitted", %{
    binding: binding
  } do
    assert :ok = run(fn -> put(binding, "one", "old") end)
    parent = self()

    holder =
      Task.async(fn ->
        run(fn ->
          Repo.transaction(fn ->
            assert :ok = put(binding, "one", "new")
            send(parent, :first_written)
            await_commit()
          end)
        end)
      end)

    assert_receive :first_written, 5_000

    try do
      reader = Task.async(fn -> run(fn -> get(binding, "one") end) end)
      writer = Task.async(fn -> run(fn -> put(binding, "two", "independent") end) end)
      assert {:ok, "old"} = Task.await(reader, 2_000)
      assert :ok = Task.await(writer, 2_000)
    after
      send(holder.pid, :commit)
    end

    assert {:ok, :ok} = Task.await(holder)
    assert {:ok, "new"} = run(fn -> get(binding, "one") end)
    assert {:ok, "independent"} = run(fn -> get(binding, "two") end)
  end

  test "concurrent replacements of the same record serialize as one row", %{binding: binding} do
    parent = self()

    first =
      Task.async(fn ->
        run(fn ->
          Repo.transaction(fn ->
            assert :ok = put(binding, "same", "first")
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:first, backend})
            await_commit()
          end)
        end)
      end)

    assert_receive {:first, first_backend}, 5_000

    second =
      Task.async(fn ->
        run(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:second, backend})
          put(binding, "same", "second")
        end)
      end)

    assert_receive {:second, second_backend}, 5_000

    try do
      run(fn ->
        PostgresLocks.assert_blocked_by(
          second_backend,
          first_backend,
          System.monotonic_time(:millisecond) + 2_000,
          poll_interval_ms: 10
        )
      end)
    after
      send(first.pid, :commit)
    end

    assert {:ok, :ok} = Task.await(first)
    assert :ok = Task.await(second)
    assert {:ok, "second"} = run(fn -> get(binding, "same") end)

    assert %{rows: [[1]]} =
             run(fn ->
               Repo.query!(
                 "SELECT count(*) FROM connect_credential_records WHERE credential_id = $1",
                 [binding.credential_id]
               )
             end)
  end

  test "writer revalidates after a revocation holding the credential lock", %{binding: binding} do
    parent = self()

    revoker =
      Task.async(fn ->
        run(fn ->
          Repo.transaction(fn ->
            assert {:ok, _} = Connect.revoke_credential_grant(binding.credential_id, :org)
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:revoked, backend})
            await_commit()
          end)
        end)
      end)

    assert_receive {:revoked, revoker_backend}, 5_000

    writer =
      Task.async(fn ->
        run(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:writing, backend})
          put(binding, "late", "must-not-save")
        end)
      end)

    assert_receive {:writing, writer_backend}, 5_000

    try do
      run(fn ->
        PostgresLocks.assert_blocked_by(
          writer_backend,
          revoker_backend,
          System.monotonic_time(:millisecond) + 2_000,
          poll_interval_ms: 10
        )
      end)
    after
      send(revoker.pid, :commit)
    end

    assert {:ok, :ok} = Task.await(revoker)
    assert {:error, :credential_revoked} = Task.await(writer)

    assert %{rows: [[0]]} =
             run(fn ->
               Repo.query!(
                 "SELECT count(*) FROM connect_credential_records WHERE credential_id = $1",
                 [binding.credential_id]
               )
             end)
  end

  defp await_commit do
    receive do
      :commit -> :ok
    after
      5_000 -> raise "transaction barrier timeout"
    end
  end

  defp run(callback), do: Sandbox.unboxed_run(Repo, callback)

  defp put(binding, key, value),
    do: document(binding, :put, %{namespace: "tctoken", key: key, value: value})

  defp get(binding, key),
    do: document(binding, :get, %{namespace: "tctoken", key: key})
end
