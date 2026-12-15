defmodule Zaq.Ingestion.Events do
  @moduledoc """
  Standardized Ingestion role event builders and dispatchers.
  """

  use Boundary, top_level?: true, deps: [Zaq], check: [aliases: true]

  alias Zaq.Event
  alias Zaq.Events.Helper

  @doc "Builds a conversion event without broadcasting materialized content."
  @spec build_convert_document_event(map(), keyword()) :: Event.t()
  def build_convert_document_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [
        action: :convert_document_to_markdown,
        confidential: true,
        trace: opts[:trace] || %{}
      ]
    )
  end

  @doc "Builds a confidential request to index selected Channels Records."
  @spec build_enqueue_index_document_event(map(), keyword()) :: Event.t()
  def build_enqueue_index_document_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [
        action: :enqueue_index_document,
        confidential: true,
        back_office: opts[:back_office] == true
      ]
    )
  end

  @doc "Builds a confidential Ingestion event to set the direct watch state of signed Records."
  def build_set_document_watch_event(request, opts \\ []) when is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [action: :set_document_watch, confidential: true]
    )
  end

  @doc "Builds an event for a processing operation whose payload must stay confidential."
  def build_processing_event(action, request, opts \\ [])
      when action in [:chunk_content, :generate_embeddings, :store_embedded_chunks] and
             is_map(request) do
    Event.new(request, :ingestion,
      actor: opts[:actor],
      opts: [action: action, confidential: true]
    )
  end

  @doc "Builds an Ingestion event that reads a document's bytes off its volume."
  @spec build_materialize_document_event(map(), keyword()) :: Event.t()
  def build_materialize_document_event(request, opts \\ []) when is_map(request) do
    Helper.build_invoke_event(:ingestion, request, :materialize_document, opts)
  end

  @spec build_and_dispatch_materialize_document_event(map(), keyword()) :: Event.t()
  def build_and_dispatch_materialize_document_event(request, opts \\ []) when is_map(request) do
    Helper.build_and_dispatch_invoke_event(:ingestion, request, :materialize_document, opts)
  end
end
