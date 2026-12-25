defmodule Zaq.Engine.Workflows.Audit.History do
  @moduledoc """
  Inspection-only evidence for ephemeral runs. Entries are appended in the
  order accepted by the execution owner, independently of workflow checkpoints.
  """

  use Ecto.Schema
  import Ecto.Query

  alias Jido.AI.Observe
  alias Zaq.Engine.Workflows.Step.Run, as: StepRun
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Repo

  @primary_key false
  schema "workflow_audit_entries" do
    field :run_id, Ecto.UUID, primary_key: true
    field :sequence, :integer, primary_key: true
    field :workflow_id, Ecto.UUID
    field :incarnation, Ecto.UUID
    field :changes, {:array, :map}
    field :recorded_at, :utc_datetime_usec
  end

  @doc "Writes one ordered transition. Retrying the same identity leaves the accepted evidence intact."
  def append(%WorkflowRun{execution_reference: {_, run_id, incarnation}} = run, sequence, changes) do
    entry = %{
      run_id: run_id,
      incarnation: incarnation,
      workflow_id: run.workflow_id,
      sequence: sequence,
      recorded_at: DateTime.utc_now(),
      changes: Enum.map(changes, &project/1)
    }

    insert(entry, 3)
  end

  @doc "Identifies the workflow resource to authorize before loading private evidence."
  def workflow_id(run_id) do
    with {:ok, id} <- Ecto.UUID.cast(run_id),
         workflow_id when not is_nil(workflow_id) <-
           Repo.one(
             from entry in __MODULE__,
               where: entry.run_id == ^id,
               limit: 1,
               select: entry.workflow_id
           ) do
      {:ok, workflow_id}
    else
      _missing -> {:error, :audit_not_found}
    end
  end

  @doc "Loads the audit entries for a run after the Engine has authorized the workflow resource."
  def list(run_id, workflow_id) do
    Repo.all(
      from entry in __MODULE__,
        where: entry.run_id == ^run_id and entry.workflow_id == ^workflow_id,
        order_by: entry.sequence,
        select: map(entry, [:sequence, :incarnation, :changes, :recorded_at])
    )
  end

  defp insert(entry, attempts_left) do
    opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

    Repo.insert_all(
      __MODULE__,
      [entry],
      [
        on_conflict: :nothing,
        conflict_target: [:run_id, :sequence],
        log: false
      ] ++ opts
    )

    :ok
  rescue
    _error in DBConnection.ConnectionError ->
      retry(entry, attempts_left)

    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in [:serialization_failure, :deadlock_detected] ->
          retry(entry, attempts_left)

        _other ->
          {:error, :audit_delivery_failed}
      end
  end

  defp retry(_entry, 1), do: {:error, :audit_delivery_failed}

  defp retry(entry, attempts_left) do
    Process.sleep(25)
    insert(entry, attempts_left - 1)
  end

  defp project(%WorkflowRun{} = run) do
    %{
      kind: "run",
      status: run.status,
      started_at: run.started_at,
      finished_at: run.finished_at
    }
  end

  defp project(%StepRun{} = step) do
    %{
      kind: "step",
      step_id: step.id,
      step_name: step.step_name,
      step_index: step.step_index,
      status: step.status,
      started_at: step.started_at,
      finished_at: step.finished_at,
      logs: Observe.sanitize_transport_payload(step.logs || [])
    }
  end

  defp project({:step_event, step_id, evidence}),
    do: %{kind: "step_event", step_id: step_id, evidence: evidence}
end
