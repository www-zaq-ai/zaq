defmodule Zaq.Engine.Workflows.Step.Run do
  @moduledoc """
  Ecto schema for a single step execution within a workflow run.

  Both execution stores record a running step before calling its action and
  record its outcome afterward. Persisted runs keep a row as a crash-safe cursor;
  ephemeral runs keep step state in memory.

  Nested Action lifecycle evidence is appended atomically to `trace_events` by
  the Workflows context. It is independent from replaceable lifecycle `logs` and
  business results; callback functions and resource bytes are never stored here.

  On resume, completed steps replay their saved results. `result_checkpoint`
  records where those results contained native Records before JSON serialization.

  Statuses:
  - `running`      — action is executing (or was mid-flight when the node crashed)
  - `paused`       — action was in-flight when run pause was requested
  - `waiting`      — action suspended pending human approval (human-in-the-loop)
  - `completed`    — action returned `{:ok, result}`
  - `failed`       — action returned `{:error, reason}` or exceeded max retries;
                     **fails the whole run** (`finalize/2`)
  - `failed_fatal` — an *isolated* per-fork `map` failure under `:skip_and_continue`/
                     `:retry`. The item genuinely failed (recorded for visibility,
                     errors recovered by `MapCollect`) but does **not** fail the run —
                     `finalize/2` only fails on `failed`/`running`. NOTE: despite the
                     name, this is the *non*-run-failing failure; the run-failing one is
                     plain `failed`.
  - `skipped`      — condition evaluated to false; downstream nodes were not executed
  - `cancelled`    — the run was cancelled before this step settled
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Engine.Workflows.ResultCheckpoint
  alias Zaq.Engine.Workflows.WorkflowRun

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(running paused waiting completed failed failed_fatal skipped cancelled)
  @replay_statuses ~w(completed failed failed_fatal skipped waiting)

  @type t :: %__MODULE__{}

  schema "workflow_action_results" do
    belongs_to :workflow_run, WorkflowRun
    field :step_name, :string
    field :step_index, :integer
    field :status, :string, default: "running"
    field :input, :map
    field :results, :map
    field :result_checkpoint, :map
    field :errors, :map
    field :logs, {:array, :map}, default: []
    field :trace_events, {:array, :map}, default: []
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  def statuses, do: @statuses

  @doc "Statuses whose recorded outcome prevents a step from executing again on resume."
  def replay_statuses, do: @replay_statuses

  @doc "Builds step attributes from an execution outcome before store-specific persistence."
  def outcome_attrs({:completed, results, logs}),
    do: %{
      status: "completed",
      results: results,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    }

  def outcome_attrs({:failed, errors, logs, opts}) do
    attrs = %{
      status: Keyword.get(opts, :status, "failed"),
      errors: errors,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    }

    case Keyword.fetch(opts, :results) do
      {:ok, results} -> Map.put(attrs, :results, results)
      :error -> attrs
    end
  end

  def outcome_attrs({:skipped, metadata, logs}),
    do: %{
      status: "skipped",
      results: metadata,
      logs: logs,
      finished_at: DateTime.utc_now(:second)
    }

  def outcome_attrs({:waiting, logs}), do: %{status: "waiting", logs: logs}

  @doc "Returns the step statuses and attribute changes for an attempt interruption."
  def interruption(kind, now, opts \\ [])

  def interruption(:pause, now, _opts),
    do: {["running"], %{status: "paused", finished_at: now}}

  def interruption(:cancel, now, _opts),
    do: {~w(running waiting paused), %{status: "cancelled", finished_at: now}}

  def interruption(:orphan, now, opts) do
    reason = Keyword.get(opts, :reason, "orphaned_step")

    message =
      Keyword.get(
        opts,
        :message,
        "This step never reported an outcome — it was left running by an earlier, " <>
          "incomplete execution attempt."
      )

    {["running"],
     %{status: "failed", errors: %{reason: reason, message: message}, finished_at: now}}
  end

  @doc "Returns completed results with their server-marked Records restored for replay."
  @spec replay_results(t()) :: map()
  def replay_results(%__MODULE__{status: "completed"} = step) do
    ResultCheckpoint.restore(step.results || %{}, step.result_checkpoint)
  end

  def changeset(step_run, attrs) do
    step_run
    |> cast(attrs, [
      :workflow_run_id,
      :step_name,
      :step_index,
      :status,
      :input,
      :results,
      :errors,
      :logs,
      :trace_events,
      :started_at,
      :finished_at
    ])
    |> validate_required([:workflow_run_id, :step_name, :step_index, :status])
    |> validate_inclusion(:status, @statuses)
    |> foreign_key_constraint(:workflow_run_id)
  end
end
