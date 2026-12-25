defmodule Zaq.Engine.Workflows.WorkflowRun do
  @moduledoc """
  Ecto schema for a single workflow execution.

  Created by a trigger. The workflow's `steps` and `settings` are snapshotted
  into this row at creation time — the `WorkflowRunAgent` never re-reads the live
  `Workflow` row. Edits to a workflow cannot affect a run already in progress.

  `source_event` stores the triggering `%Zaq.Event{}` as JSONB via
  `Zaq.Types.WorkflowEvent`. It is loaded back as a `%Zaq.Event{}` struct —
  callers access fields directly (e.g. `run.source_event.trace_id`).

  Statuses:
  - `pending`      — created, agent not yet started
  - `running`      — agent actively executing steps
  - `waiting`      — a `HumanInTheLoop` step suspended execution pending approval
  - `paused`       — externally paused; resume via `Workflows.resume_run/2`
  - `completed`    — all steps finished successfully and a terminal (leaf) step completed
  - `incomplete`   — execution reached quiescence without any terminal (leaf) step
                     completing: a branch was pruned by a false edge condition or
                     starved before reaching the workflow's end. Not a failure (no
                     step errored) but not a success either — the run stopped short
                     of its end. See `WorkflowRunAgent.finalize/2`.
  - `failed`       — a step exceeded retries or a fatal error occurred
  - `cancelled`    — explicitly cancelled before completion
  - `interrupted`  — node restarted while run was executing; use
                     `Workflows.interrupt_run/1` to mark it and surface it in the BO
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Engine.Workflows.Workflow

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(pending running waiting paused completed incomplete failed cancelled interrupted)

  @type t :: %__MODULE__{}

  schema "workflow_runs" do
    belongs_to :workflow, Workflow
    field :steps_snapshot, :map
    field :settings_snapshot, :map, default: %{}
    field :status, :string, default: "pending"
    field :source_event, Zaq.Types.WorkflowEvent
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
    field :log_summary, :map
    field :audit_destination, :string, default: "database"
    field :execution_attempt, Ecto.UUID

    # Assembled `Runic.Workflow` for this run, prepared in-memory by
    # `Workflows.create_run/4`. Holds closures/function references, so it is
    # never persisted — the durable artifact remains `steps_snapshot`.
    field :prepared_dag, :any, virtual: true
    field :prepared_dag_config, :any, virtual: true
    # Jido nodes capture this attempt during preparation. The driver claims the
    # same attempt before executing them, and a resume prepares a fresh attempt.
    field :prepared_dag_attempt, Ecto.UUID, virtual: true
    field :prepared_dag_deadline_ms, :integer, virtual: true
    field :execution_reference, :any, virtual: true

    timestamps(type: :utc_datetime)
  end

  def statuses, do: @statuses

  @doc "Builds a failed run transition when the snapshot could not produce an executable graph."
  def build_failure_attrs(reason) do
    %{
      status: "failed",
      finished_at: DateTime.utc_now(:second),
      log_summary: %{
        error: format_build_error(reason),
        failed_step_count: 0,
        failed_steps: [],
        step_count: 0
      }
    }
  end

  @doc "Failure details for work stopped by an invocation deadline."
  def execution_timeout_error do
    %{reason: "execution_timeout", message: "The workflow execution deadline was exceeded."}
  end

  @doc "Builds a terminal run transition after its in-flight steps have been settled."
  def execution_timeout_attrs(step_runs, now) do
    failed_steps = for step <- step_runs, step.status == "failed", do: step.step_name
    summary = step_runs |> summarize_steps(failed_steps) |> Map.put(:reason, "execution_timeout")
    %{status: "failed", finished_at: now, log_summary: summary}
  end

  @doc "Summarizes recorded steps for progress and terminal run outcomes."
  def summarize_steps(step_runs, failed_steps) do
    %{
      step_count: length(step_runs),
      failed_step_count: length(failed_steps),
      failed_steps: failed_steps,
      timeline:
        Enum.map(step_runs, fn step ->
          %{
            step_name: step.step_name,
            step_index: step.step_index,
            status: step.status,
            started_at: step.started_at,
            finished_at: step.finished_at,
            logs: step.logs || []
          }
        end)
    }
  end

  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :workflow_id,
      :steps_snapshot,
      :settings_snapshot,
      :status,
      :source_event,
      :started_at,
      :finished_at,
      :log_summary
    ])
    |> validate_required([:workflow_id, :steps_snapshot, :source_event, :status])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:audit_destination, ["database", "none"])
    |> foreign_key_constraint(:workflow_id)
  end

  defp format_build_error(:invalid_steps),
    do: "Workflow steps configuration is invalid or missing."

  defp format_build_error(:empty_dag),
    do: "Workflow has no nodes configured."

  defp format_build_error({:unknown_node_type, type}),
    do: "Unknown node type \"#{type}\". Expected \"action\" or \"agent\"."

  defp format_build_error({:unknown_module, nil}),
    do: "A node is missing its module configuration."

  defp format_build_error({:unknown_module, mod}),
    do: "Module not found: \"#{mod}\". Check that the module name is spelled correctly."

  defp format_build_error({:unknown_node, name}),
    do: "An edge references node \"#{name}\" which does not exist."

  defp format_build_error({:invalid_edge_condition, _}),
    do: "An edge has an invalid condition configuration."

  defp format_build_error({:invalid_start_edge, to}),
    do:
      ~s(The "start" edge to node "#{to}" must declare a mapping or condition; ) <>
        "a no-op start edge would shadow the node without transforming the trigger payload."

  defp format_build_error({:duplicate_start_edge, to}),
    do: ~s(Multiple "start" edges target node "#{to}"; at most one is allowed per node.)

  defp format_build_error({:contract_violation, mod, missing}),
    do:
      "Module #{inspect(mod)} does not satisfy the Action contract. Missing: #{inspect(missing)}."

  defp format_build_error(reason), do: inspect(reason)
end
