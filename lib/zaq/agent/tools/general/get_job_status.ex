defmodule Zaq.Agent.Tools.General.GetJobStatus do
  @moduledoc "Reads status for an authorized tree of background jobs."

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Event
  alias Zaq.NodeRouter

  use Zaq.Engine.Workflows.Action,
    name: "get_job_status",
    description: """
    Read a background job tree by root job ID. Details list active jobs first.
    A bounded wait can return an in-progress snapshot; use the terminal and successful fields.
    """,
    schema:
      Zoi.object(
        %{
          root_job_id: Zoi.integer() |> Zoi.positive(),
          wait_ms: Zoi.integer() |> Zoi.min(0) |> Zoi.max(3_000) |> Zoi.default(0),
          limit: Zoi.integer() |> Zoi.min(1) |> Zoi.max(100) |> Zoi.default(25),
          offset: Zoi.integer() |> Zoi.min(0) |> Zoi.default(0),
          include_completed: Zoi.boolean() |> Zoi.default(false)
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(%{
        root_job_id: Zoi.integer(),
        total: Zoi.integer(),
        counts: Zoi.map(),
        result: Zoi.map() |> Zoi.nullable(),
        terminal: Zoi.boolean(),
        successful: Zoi.boolean(),
        details: Zoi.list(Zoi.map()),
        next_offset: Zoi.integer() |> Zoi.nullable(),
        suggested_poll_ms: Zoi.integer() |> Zoi.nullable()
      })

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{root_job_id: _} = params, context) do
    event = Event.new(params, :engine, actor: context[:actor], opts: [action: :get_job_status])
    router = context[:node_router] || NodeRouter
    router.dispatch(event).response
  end

  def run(params, context) do
    with {:ok, validated} <- ActionContract.validate(__MODULE__, params) do
      run(validated, context)
    end
  end
end
