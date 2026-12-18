defmodule Zaq.Agent.Tools.Ingestion.SetDocumentWatch do
  @moduledoc "Sets the direct watch state of signed file and folder Records."

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Contracts.DocumentSelection
  alias Zaq.Ingestion.Events
  alias Zaq.NodeRouter

  use Zaq.Engine.Workflows.Action,
    name: "set_document_watch",
    description: "Start or stop watching one or more signed file or folder Records.",
    schema: DocumentSelection.watch_schema(),
    output_schema:
      Zoi.object(%{
        updated: Zoi.integer(),
        skipped: Zoi.integer(),
        results:
          Zoi.list(
            Zoi.object(%{
              id: Zoi.string(),
              source: Zoi.string() |> Zoi.optional(),
              status: Zoi.string(),
              reason: Zoi.string() |> Zoi.optional()
            })
          ),
        teardown_errors: Zoi.list(Zoi.object(%{source: Zoi.string(), reason: Zoi.string()}))
      })

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(params, context) do
    with {:ok, input} <- ActionContract.validate(__MODULE__, params) do
      event = Events.build_set_document_watch_event(input, actor: context[:actor])
      router = context[:node_router] || NodeRouter
      router.dispatch(event).response
    end
  end
end
