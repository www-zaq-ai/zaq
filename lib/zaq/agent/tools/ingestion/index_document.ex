defmodule Zaq.Agent.Tools.Ingestion.IndexDocument do
  @moduledoc "Enqueues a signed document for indexing by the Ingestion role."

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Contracts.DocumentSelection
  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.Events
  alias Zaq.NodeRouter

  use Zaq.Engine.Workflows.Action,
    name: "index_document",
    description: """
    Queue one signed file or folder Record, or a list of Records, for indexing.
    Lazy files are downloaded via their Channels provider. Source files are limited
    to 20 MiB after decoding. Supply a UUID for the attempt and use GetJobStatus
    with the returned root job ID.
    """,
    schema: DocumentSelection.index_schema(),
    output_schema: Zoi.object(%{root_job_id: Zoi.integer() |> Zoi.positive()})

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{attempt_id: _, record: %Record{}} = params, context), do: dispatch(params, context)
  def run(%{attempt_id: _, records: [_ | _]} = params, context), do: dispatch(params, context)

  def run(params, context) do
    with {:ok, validated} <- ActionContract.validate(__MODULE__, params) do
      run(validated, context)
    end
  end

  defp dispatch(params, context) do
    event = Events.build_enqueue_index_document_event(params, actor: context[:actor])
    router = context[:node_router] || NodeRouter
    router.dispatch(event).response
  end
end
