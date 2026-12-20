defmodule Zaq.Storage.MountUpgrade.CutoverTransaction do
  @moduledoc """
  Shared SQL writer exclusion for offline mount-upgrade preview and execution.

  Explicit trusted maintenance and operator confirmations are prerequisites, not
  proof that filesystem writers or incompatible nodes have stopped. A fixed
  advisory transaction lock serializes runners. Fixed-order table locks exclude
  config, catalog, grant, indexed-source and report inserts/updates/deletes while
  the production callback runs. They do not freeze the filesystem.
  """

  alias Zaq.Repo

  @lock_namespace 350_048
  @lock_version 1
  @transaction_timeout 600_000
  @tables "channel_configs, documents, notification_admin_reports, resource_permissions, storage_entries, storage_mount_upgrade_runs, storage_mounts"

  @doc "Runs one offline producer callback under bounded, transaction-scoped writer exclusion."
  @spec run(keyword(), (-> term())) :: {:ok, term()} | {:error, term()}
  def run(opts, callback) when is_function(callback, 0) do
    with :ok <- prerequisites(opts) do
      locked_transaction(opts, callback)
    end
  end

  defp prerequisites(opts) do
    timeout = Keyword.get(opts, :lock_timeout, 5_000)

    cond do
      Keyword.get(opts, :skip_permissions) != true ->
        {:error, :unauthorized}

      Keyword.get(opts, :offline) != true ->
        {:error, :offline_required}

      Keyword.get(opts, :writers_stopped) != true ->
        {:error, :writers_not_stopped}

      Keyword.get(opts, :backup_confirmed) != true ->
        {:error, :backup_not_confirmed}

      not (is_integer(timeout) and timeout > 0 and timeout <= @transaction_timeout) ->
        {:error, :invalid_lock_timeout}

      true ->
        :ok
    end
  end

  defp locked_transaction(opts, callback) do
    Repo.transaction(
      fn ->
        timeout = "#{Keyword.get(opts, :lock_timeout, 5_000)}ms"
        Repo.query!("SELECT set_config('lock_timeout', $1, true)", [timeout])

        case Repo.query!("SELECT pg_try_advisory_xact_lock($1, $2)", [
               @lock_namespace,
               @lock_version
             ]).rows do
          [[true]] -> :ok
          [[false]] -> Repo.rollback(:upgrade_in_progress)
        end

        Repo.query!("LOCK TABLE #{@tables} IN SHARE ROW EXCLUSIVE MODE")
        callback.()
      end,
      timeout: @transaction_timeout
    )
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available,
        do: {:error, :maintenance_lock_timeout},
        else: reraise(error, __STACKTRACE__)
  end
end
