defmodule Zaq.Engine.TriggerNode do
  @moduledoc """
  Fires all active workflows associated with a trigger event_name, in parallel.

  Called by `Engine.EventRegistry` when a known trigger event is received.
  Queries `Workflows.list_trigger_workflows/1` for active workflows linked
  to the given event_name, then creates and starts a run for each in parallel
  via `Task.Supervisor.async_stream_nolink/4`. Each run executes as a child of
  `Zaq.TaskSupervisor`, **not linked** to the process that called `fire/2` (that
  caller is itself just a bare task spawned by
  `Engine.EventRegistry.fire_or_register/3`). A bare `Task.async_stream/3` would
  link every spawned run to that caller, so the caller dying for any reason
  unrelated to a run in progress (a supervisor restart, a code reload) would
  take down every in-flight run with it — silently, since a linked `:kill`
  propagation bypasses `StepRunner`'s own crash logging entirely. Using the
  `_nolink` variant means an in-flight run's fate is decoupled from its
  dispatcher's, while `fire/2` still only returns once every triggered run has
  actually finished — many callers (nested/chained workflow triggers, HITL
  suspension tests, the run's own `source_event` propagation checks) depend on
  that synchronous-completion contract. Non-blocking launch without waiting is
  what `Workflows.start_run_async/2` is for — the manual "Run Now" / resume
  actions in the BO LiveView use that instead, since their caller already
  discards the result and relies on PubSub broadcasts for progress.

  Propagates the triggering event's payload and trace_id into the run's
  `source_event.assigns.input`, making the event payload available as the
  initial fact for the starting node. The triggering event's `actor` is copied
  onto the `source_event` so steps can authorize against the person who caused
  the run; an explicit machine marker on the triggering event's `assigns` (set by
  the dispatcher — `DispatchEvent` or `CronTriggerWorker`) translates to
  `assigns.skip_permissions = true`. The marker is read from `assigns`, never the
  request payload, so a scalar payload can't crash the trigger — and a missing
  actor alone never grants the bypass.

  Failures in individual workflow runs do not crash the TriggerNode call —
  errors are logged but do not propagate.
  """

  require Logger

  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor

  @spec fire(String.t(), map()) :: :ok
  def fire(event_name, event) when is_binary(event_name) do
    case event_options(event) do
      {:ok, overrides} ->
        Zaq.TaskSupervisor
        |> Task.Supervisor.async_stream_nolink(
          Workflows.list_trigger_workflows(event_name),
          &run_workflow(&1, event, overrides),
          ordered: false,
          on_timeout: :kill_task,
          timeout: :infinity
        )
        |> Stream.run()

      {:error, :invalid_workflow_execution_options} ->
        Logger.error("TriggerNode: invalid workflow execution options for #{event_name}")
    end

    :ok
  end

  defp run_workflow({trigger, workflow}, incoming_event, overrides) do
    source_event = build_source_event(workflow, incoming_event)
    defaults = [mode: trigger.execution_mode]

    defaults =
      if trigger.audit_destination,
        do: defaults ++ [audit_destination: trigger.audit_destination],
        else: defaults

    opts = Keyword.merge(defaults, overrides)

    case Workflows.create_and_start_run(workflow, source_event, %{}, opts) do
      {:ok, _completed_run} ->
        :ok

      {:error, reason} ->
        Logger.error("TriggerNode: failed to run workflow #{workflow.id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Invocation overrides belong to the server-built event envelope, not to the
  # request (even when it contains a nested event) or a plain event map.
  defp event_options(%Event{opts: opts}) do
    with true <- Keyword.keyword?(opts),
         execution_opts <- Keyword.get(opts, :workflow_execution, []),
         true <- Keyword.keyword?(execution_opts),
         {:ok, overrides} <- Keyword.validate(execution_opts, [:mode, :audit_destination]) do
      {:ok, Keyword.take(opts, [:config]) ++ overrides}
    else
      _invalid -> {:error, :invalid_workflow_execution_options}
    end
  end

  defp event_options(_event), do: {:ok, []}

  defp build_source_event(workflow, incoming_event) do
    trace_id =
      case incoming_event do
        %{trace_id: tid} when not is_nil(tid) -> tid
        _ -> Ecto.UUID.generate()
      end

    event =
      Event.new(
        %{trigger_type: :event, workflow_id: workflow.id},
        :engine,
        name: :workflow_run_triggered,
        trace_id: trace_id
      )

    input = build_input(incoming_event)

    %{
      event
      | actor: incoming_actor(incoming_event),
        assigns: %{
          trigger_type: :event,
          workflow_id: workflow.id,
          input: input,
          skip_permissions: machine_marked?(incoming_event)
        }
    }
  end

  defp build_input(incoming_event) do
    Map.get(incoming_event, :request) || Map.get(incoming_event, "request") || %{}
  end

  defp incoming_actor(incoming_event) do
    case ExecutionActor.from_event_request(incoming_event) do
      {:ok, actor} -> actor
      {:error, :missing_execution_actor} -> nil
      # JSON persistence cannot preserve conflicting atom/string aliases. Keep an
      # explicitly invalid declaration so an Agent step still fails closed.
      {:error, :invalid_execution_actor} -> %{}
    end
  end

  # The bypass requires an explicit machine marker on the event's `assigns`
  # (side-channel metadata set by the dispatcher — `DispatchEvent` /
  # `CronTriggerWorker`), never derived from the request payload. An absent
  # actor must never imply it (nil is not a grant), and only the boolean `true`
  # grants it. Reading `assigns` (not the request) means a scalar payload can
  # never crash the trigger.
  defp machine_marked?(incoming_event) when is_map(incoming_event) do
    assigns = Map.get(incoming_event, :assigns) || Map.get(incoming_event, "assigns")

    is_map(assigns) and
      (Map.get(assigns, :machine) == true or Map.get(assigns, "machine") == true)
  end
end
