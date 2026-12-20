defmodule Zaq.Storage.MountUpgrade.Executor do
  @moduledoc """
  Executes the explicitly offline, atomic mount-identity cutover.

  Preview and execute share writer exclusion and the same snapshot/report owners.
  Execution requires the reviewed fingerprint, binds complete clean trees without
  changing their UUIDs or grants, revokes all classified ambiguous source/indexed
  grants, and records original facts plus Engine intent in one transaction.

  Exact retry reads the saved run first, not already-revoked grant rows. Publication
  goes through Engine only after the outermost commit; failure leaves durable
  intent pending and does not turn committed cleanup into a retryable data error.
  The caller must stop filesystem/application writers and retain coordinated
  backups. SQL locks and operator flags do not establish that operational fact.
  """

  alias Zaq.{Event, NodeRouter, Permissions, Repo}
  alias Zaq.Storage.{EntryCatalog, Mount}
  alias Zaq.Storage.MountUpgrade.{CutoverTransaction, Report, Run, Snapshot}

  @doc "Returns the complete reviewed report, or saved run facts on an already-recorded cutover."
  @spec preview(keyword()) :: {:ok, map()} | {:error, term()}
  def preview(opts) do
    CutoverTransaction.run(opts, fn ->
      case Run.fetch(skip_permissions: true) do
        {:ok, run} ->
          %{
            fingerprint: run.snapshot_fingerprint,
            counts: run.facts["counts"],
            body: Jason.encode!(run.facts, pretty: true),
            run_id: run.id
          }

        {:error, :not_found} ->
          {_snapshot, report} = collect!(opts)

          %{
            fingerprint: report.fingerprint,
            counts: report.facts["counts"],
            body: report.body,
            run_id: nil
          }
      end
    end)
  end

  @doc "Applies only the exact reviewed snapshot; publication errors leave the recorded result intact."
  @spec execute(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def execute(fingerprint, opts) do
    with :ok <- reviewed_fingerprint(fingerprint),
         {:ok, result} <-
           CutoverTransaction.run(opts, fn -> execute_locked(fingerprint, opts) end) do
      {:ok, Map.put(result, :publication, publication(result.run, opts))}
    end
  end

  defp reviewed_fingerprint(value) do
    if is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value),
      do: :ok,
      else: {:error, :invalid_fingerprint}
  end

  @doc "Retries the saved Engine intent after commit without rescanning or repeating cleanup."
  @spec publish_saved(keyword()) :: {:ok, term()} | {:error, term()}
  def publish_saved(opts \\ []) do
    with {:ok, run} <- Run.fetch(opts) do
      case publication(run, opts) do
        :not_required -> {:ok, :not_required}
        :deferred_until_commit -> {:error, :report_not_committed}
        response -> response
      end
    end
  end

  defp execute_locked(fingerprint, opts) do
    case Run.fetch(skip_permissions: true) do
      {:ok, run} ->
        require_fingerprint!(fingerprint, run.snapshot_fingerprint)
        %{run: run, replayed?: true}

      {:error, :not_found} ->
        apply_snapshot(fingerprint, opts)
    end
  end

  defp apply_snapshot(fingerprint, opts) do
    {snapshot, report} = collect!(opts)
    require_fingerprint!(fingerprint, report.fingerprint)
    Enum.each(snapshot.classification.trees, &bind_clean_tree!/1)
    ids = MapSet.new(report.facts["affected_storage_entry_ids"])
    source_grants = Enum.filter(snapshot.storage_grants, &MapSet.member?(ids, &1.resource_id))
    Enum.each(source_grants ++ snapshot.indexed.grants, &revoke!/1)

    case Run.record(report, skip_permissions: true) do
      {:ok, run} -> %{run: run, replayed?: false}
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp collect!(opts) do
    with {:ok, snapshot} <- Snapshot.collect(opts), {:ok, report} <- Report.build(snapshot) do
      {snapshot, report}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp require_fingerprint!(expected, actual) do
    if expected != actual, do: Repo.rollback(:snapshot_changed)
  end

  defp bind_clean_tree!(%{status: :ambiguous}), do: :ok

  defp bind_clean_tree!(tree) do
    with {:ok, mount} <- Mount.ensure(tree.root_path),
         {:ok, _count} <- EntryCatalog.bind_legacy_tree(tree, mount) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp revoke!(grant) do
    case Permissions.revoke({grant.resource_type, grant.resource_id}, grant) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp publication(%Run{admin_report_id: nil}, _opts), do: :not_required

  defp publication(run, opts) do
    if Repo.in_transaction?(), do: :deferred_until_commit, else: publish(run, opts)
  end

  defp publish(run, opts) do
    event =
      Event.new(%{report_id: run.admin_report_id}, :engine,
        opts: [
          action: :publish_admin_report,
          confidential: true,
          skip_permissions: true,
          deliver: Keyword.get(opts, :deliver, true)
        ]
      )

    case NodeRouter.dispatch(event) do
      %Event{response: response} when not is_nil(response) -> response
      {:error, reason} -> {:error, reason}
      _response -> {:error, :engine_unavailable}
    end
  rescue
    _error -> {:error, :publication_failed}
  catch
    :exit, _reason -> {:error, :engine_unavailable}
  end
end
