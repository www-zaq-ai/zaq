defmodule Zaq.Agent.Tools.Workflow.ScheduleAction do
  @moduledoc """
  Workflow action that schedules another registered action for later execution.

  `scheduled_at` must be an absolute UTC ISO8601 datetime. Use
  `workflow.to_utc_datetime` upstream when a caller starts with a delay or a
  timezone-qualified datetime.
  """

  use Zaq.Engine.Workflows.Action,
    name: "schedule_action",
    description: "Create or update a pending scheduled action by schedule id.",
    schema:
      Zoi.object(
        %{
          schedule_id: Zoi.string(description: "Stable identifier for this schedule."),
          action_key:
            Zoi.string(
              description: "Tool registry key for the action to run when the schedule fires."
            ),
          params: Zoi.map(description: "Params map passed to the scheduled action."),
          scheduled_at:
            Zoi.string(description: "Absolute UTC ISO8601 datetime, e.g. 2026-07-15T12:00:00Z.")
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(%{
        schedule_id: Zoi.string(),
        job_id:
          Zoi.integer(description: "Use as root_job_id in basic.get_job_status.")
          |> Zoi.positive(),
        scheduled_at:
          Zoi.string(description: "Scheduled time as an absolute UTC ISO8601 datetime.")
      })

  alias Jido.Action.{Schema, Tool}
  alias Zaq.Event
  alias Zaq.MapUtils
  alias Zaq.NodeRouter

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params) do
    schema = schema()
    params = Tool.convert_params_using_schema(params, schema)

    # Jido separates unknown keys before passing the remaining input to Zoi.
    case Map.drop(params, Schema.known_keys(schema)) do
      leftovers when map_size(leftovers) == 0 -> {:ok, params}
      _ -> {:error, "Unexpected schedule_action input fields"}
    end
  end

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(params, context) do
    with {:ok, scheduled_at} <- parse_utc_scheduled_at(MapUtils.fetch(params, :scheduled_at)),
         {:ok, job} <-
           schedule(
             %{
               schedule_id: MapUtils.fetch(params, :schedule_id),
               action_key: MapUtils.fetch(params, :action_key),
               params: MapUtils.fetch(params, :params),
               scheduled_at: scheduled_at
             },
             context
           ) do
      {:ok,
       %{
         schedule_id: MapUtils.fetch(job.args, :schedule_id),
         job_id: job.id,
         scheduled_at: DateTime.to_iso8601(job.scheduled_at)
       }}
    end
  end

  defp schedule(request, context) do
    event =
      Event.new(request, :engine,
        actor: context[:actor],
        opts: [action: :schedule_action, confidential: true]
      )

    router = context[:node_router] || NodeRouter
    router.dispatch(event).response
  end

  defp parse_utc_scheduled_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> {:ok, datetime}
      {:ok, _datetime, _offset} -> {:error, "scheduled_at must be UTC"}
      {:error, _} -> {:error, "scheduled_at must be a valid UTC ISO8601 datetime"}
    end
  end

  defp parse_utc_scheduled_at(_), do: {:error, "scheduled_at must be a UTC ISO8601 string"}
end
