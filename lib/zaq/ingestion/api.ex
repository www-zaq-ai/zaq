defmodule Zaq.Ingestion.Api do
  @moduledoc """
  Ingestion role boundary module used by `Zaq.NodeRouter.dispatch/1`.
  """

  @behaviour Zaq.InternalBoundaries

  alias Zaq.Accounts.{BOActor, People}
  alias Zaq.Contracts.Record
  alias Zaq.Event
  alias Zaq.Events.TrustedContext
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    ChunkLanguages,
    ChunkPreparation,
    Document,
    DocumentAccess,
    DocumentConversion,
    DocumentIngestionSummary,
    DocumentProcessor,
    DocumentWatch,
    EmbeddedChunkStorage,
    EmbeddingGeneration,
    IndexRequest,
    IngestBatchWorker,
    KnowledgeChunks
  }

  alias Zaq.InternalBoundaries
  alias Zaq.Oban.JobTracking
  alias Zaq.Permissions

  @impl true
  def handle_event(
        %Event{request: input, opts: opts} = event,
        :convert_document_to_markdown,
        _context
      ) do
    trace =
      Map.take(opts[:trace] || %{}, [
        :tool_call_id,
        :tool_invocation_path,
        :on_tool_event,
        :tool_event_sink
      ])

    %{event | response: DocumentConversion.convert(input, trace)}
  end

  def handle_event(%Event{request: input} = event, :chunk_content, _context) do
    %{event | response: ChunkPreparation.prepare(input)}
  end

  def handle_event(%Event{request: input} = event, :generate_embeddings, _context) do
    %{event | response: EmbeddingGeneration.generate(input)}
  end

  def handle_event(%Event{request: input} = event, :store_embedded_chunks, _context) do
    %{event | response: EmbeddedChunkStorage.store(input, %{actor: event.actor})}
  end

  def handle_event(
        %Event{request: %{attempt_id: _} = input, opts: opts} = event,
        :enqueue_index_document,
        _context
      ) do
    response =
      if opts[:confidential] do
        IndexRequest.admit(input, %{
          actor: event.actor,
          back_office: opts[:back_office] == true
        })
      else
        {:error, :confidential_dispatch_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{request: request} = event, :process_data_source_changes, _context)
      when is_map(request) do
    response =
      cond do
        event.opts[:skip_permissions] == true and event.opts[:confidential] == true ->
          context = event |> TrustedContext.from_event() |> Map.from_struct()
          Ingestion.process_data_source_changes(request, context)

        removal_notification?(request) ->
          with {:ok, _user} <- BOActor.current_user(event.actor) do
            Ingestion.process_data_source_changes(
              Map.take(request, [:provider, :config_id, :force_delete, :signals])
            )
          end

        true ->
          {:error, :unauthorized}
      end

    %{event | response: response}
  end

  def handle_event(%Event{} = event, :list_index_batch_expansions, _context) do
    %{event | response: JobTracking.list_owner_roots(IngestBatchWorker, event.actor)}
  end

  def handle_event(%Event{request: input, opts: opts} = event, :set_document_watch, _context) do
    response =
      if opts[:confidential] do
        DocumentWatch.set(input, %{actor: event.actor})
      else
        {:error, :confidential_dispatch_required}
      end

    %{event | response: response}
  end

  def handle_event(%Event{request: %{records: records}} = event, :enrich_records, _context)
      when is_list(records) do
    %{event | response: Ingestion.enrich_records(records)}
  end

  def handle_event(%Event{request: %{query: query}} = event, :list_document_sources, _context)
      when is_binary(query) do
    ingestion_module = Keyword.get(event.opts, :ingestion_module, Ingestion)
    %{event | response: ingestion_module.list_document_sources(query)}
  end

  def handle_event(
        %Event{request: %{access_opts: opts}} = event,
        :list_files_with_ingestion_status,
        _context
      )
      when is_list(opts) do
    %{event | response: DocumentAccess.list_files_with_ingestion_status(opts)}
  end

  def handle_event(%Event{} = event, :list_chunk_languages, _context) do
    inventory = Keyword.get(event.opts, :chunk_languages, ChunkLanguages)
    %{event | response: {:ok, inventory.list()}}
  end

  def handle_event(
        %Event{request: %{chunk_ids: ids, access_opts: access_opts}} = event,
        :get_knowledge_base_chunks,
        _context
      )
      when is_list(access_opts) do
    %{event | response: KnowledgeChunks.fetch(ids, access_opts)}
  end

  def handle_event(
        %Event{request: %{keyword_chunks: lexical, semantic_chunks: vector}} = event,
        :fuse_knowledge_results,
        _context
      )
      when is_list(lexical) and is_list(vector) do
    %{event | response: DocumentProcessor.fuse_chunks(lexical, vector)}
  end

  def handle_event(
        %Event{request: %{source: source}, actor: actor} = event,
        :get_ingestion_details,
        _context
      )
      when is_binary(source) and is_map(actor) do
    response =
      case Document.get_by_source(source) do
        %Document{content: content} = document when is_binary(content) ->
          person = actor[:person_id] && People.get_person(actor[:person_id])

          if not is_nil(actor[:user_id]) and
               Permissions.can?(person, :read, document,
                 skip_permissions: actor[:skip_permissions] == true
               ) do
            {:ok, %{content: content, summary: DocumentIngestionSummary.current(document)}}
          else
            {:error, :unauthorized}
          end

        _ ->
          {:error, :not_found}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{sources: sources}, actor: %{user_id: user_id} = actor} = event,
        :ingestion_summaries,
        _context
      )
      when is_list(sources) and not is_nil(user_id) do
    %{event | response: DocumentIngestionSummary.for_sources(sources, actor)}
  end

  def handle_event(
        %Event{
          request: %{chunks: chunks, max_total_results: maximum, token_budget: token_budget}
        } = event,
        :limit_knowledge_results,
        _context
      )
      when is_list(chunks) do
    processor = event.opts[:document_processor] || DocumentProcessor

    response =
      case processor.limit_chunks(chunks, maximum, token_budget) do
        {:error, _} = error -> error
        limited when is_list(limited) -> {:ok, limited}
      end

    %{event | response: response}
  end

  def handle_event(
        %Event{request: %{query: query, access_opts: access_opts}} = event,
        :search_knowledge_base,
        _context
      )
      when is_binary(query) and is_list(access_opts) do
    processor = event.opts[:document_processor] || DocumentProcessor
    %{event | response: processor.query_extraction(query, access_opts)}
  end

  def handle_event(
        %Event{
          request: %{
            provider: provider,
            config_id: config_id,
            affected_file_ids: affected_file_ids
          }
        } = event,
        :sync_data_source_permission_projection,
        _context
      )
      when is_list(affected_file_ids) do
    ingestion_module = Keyword.get(event.opts, :ingestion_module, Ingestion)

    %{
      event
      | response:
          ingestion_module.sync_data_source_permission_projection(
            provider,
            config_id,
            affected_file_ids,
            TrustedContext.from_event(event)
          )
    }
  end

  def handle_event(%Event{} = event, action, _context),
    do: InternalBoundaries.default_handle_event(event, action)

  defp removal_notification?(%{
         force_delete: true,
         signals: [%{removed: true, record: %Record{}}]
       }),
       do: true

  defp removal_notification?(_request), do: false
end
