defmodule Zaq.Agent.Tools.Ingestion.IndexDocument do
  @moduledoc """
  Converts and indexes a source-backed download through the composable ingestion Actions.

  Start with a materialized Record and a stable attempt UUID. Once storage has
  started, retry with that UUID alone to reuse the saved Markdown and skip stored
  indices. If storage has not started, supply the original download again.
  """

  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.ActionContract

  alias Zaq.Agent.Tools.Ingestion.{
    ChunkContent,
    ConvertDocumentToMarkdown,
    GenerateEmbeddings,
    StoreEmbeddedChunks
  }

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.Events
  alias Zaq.NodeRouter

  @batch_size 16
  @max_chunks 256
  @processing_budget_ms 180_000
  @tool_timeout_ms 185_000

  use Zaq.Engine.Workflows.Action,
    name: "index_document",
    description: """
    Convert, chunk, embed and index a signed source document. Use below a trusted
    Back Office super-admin actor. Start with the Record from DownloadDocument and
    a new attempt UUID. Retry with that UUID, omitting the Record once storage
    has started. Returns per-chunk outcomes rather than document text or vectors.
    """,
    schema:
      Zoi.object(
        %{
          attempt_id: Zoi.string(description: "Stable UUID for this indexing attempt"),
          record:
            Record.zoi_type(
              verify_provenance: false,
              description: "Materialized DownloadDocument Record with verified source provenance"
            )
            |> Zoi.optional(),
          reservation_id:
            Zoi.string(description: "Existing early refresh reservation") |> Zoi.optional(),
          image_handling:
            Zoi.string(description: "Optional; describe for PDF or ignore for Office")
            |> Zoi.optional()
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(%{
        attempt_id: Zoi.string(),
        document_id: Zoi.integer() |> Zoi.nullable(),
        results:
          Zoi.list(
            Zoi.object(%{
              chunk_index: Zoi.integer() |> Zoi.positive(),
              status: Zoi.enum(["stored", "already_stored", "error", "not_attempted"]),
              error: Zoi.string() |> Zoi.optional(),
              retry_after_seconds: Zoi.integer() |> Zoi.min(0) |> Zoi.optional()
            })
          )
      })

  @doc "Advertises the coordinator's processing budget to the Agent tool runtime."
  @spec tool_timeout_ms() :: pos_integer()
  def tool_timeout_ms, do: @tool_timeout_ms

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{attempt_id: attempt_id} = params, context) do
    deadline = System.monotonic_time(:millisecond) + @processing_budget_ms

    with {:ok, source} <- source_reference(params[:record]),
         {:ok, refresh} <- prepare_refresh(params, source, context),
         {:ok, markdown} <- prepare_markdown(refresh, params, context, deadline),
         {:ok, %{chunks: chunks}} <-
           execute(ChunkContent, %{content: markdown}, context, deadline, :chunking_failed),
         :ok <- validate_chunk_count(chunks),
         {:ok, pending, stored} <- remaining_chunks(chunks, refresh.stored_chunks) do
      storage = %{attempt_id: attempt_id}

      storage =
        if refresh[:reservation_id],
          do: Map.put(storage, :reservation_id, refresh.reservation_id),
          else: storage

      state = %{
        storage: start_params(storage, refresh, source, markdown),
        document_id: refresh[:document_id],
        results: stored
      }

      context = Map.put(context, :index_markdown_digest, :crypto.hash(:sha256, markdown))
      state = process_batches(Enum.chunk_every(pending, @batch_size), state, context, deadline)

      {:ok,
       %{
         attempt_id: attempt_id,
         document_id: state.document_id,
         results: Enum.sort_by(state.results, & &1.chunk_index)
       }}
    end
  end

  def run(params, context) when is_map(params) do
    case ActionContract.validate(__MODULE__, params) do
      {:ok, validated} -> run(validated, context)
      {:error, _validation} -> {:error, :invalid_index_document_input}
    end
  end

  def run(_params, _context), do: {:error, :invalid_index_document_input}

  defp source_reference(nil), do: {:ok, nil}

  defp source_reference(%Record{content: content, provenance_ref: reference} = record)
       when is_binary(content) and is_binary(reference),
       do: {:ok, Map.take(record, [:provenance_ref, :name, :mime_type, :url])}

  defp source_reference(%{} = serialized) when not is_struct(serialized) do
    with {:ok, record} <- Record.from_map(serialized), do: source_reference(record)
  end

  defp source_reference(_record), do: {:error, :materialized_source_record_required}

  defp prepare_refresh(params, source, context) do
    request = params |> Map.take([:attempt_id, :reservation_id]) |> Map.put(:record, source)
    event = Events.build_prepare_chunk_indexing_event(request, actor: context[:actor])
    router = context[:node_router] || NodeRouter

    case router.dispatch(event).response do
      {:ok, refresh} -> {:ok, refresh}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :chunk_refresh_unavailable}
    end
  end

  defp prepare_markdown(%{markdown: markdown}, _params, _context, _deadline), do: {:ok, markdown}

  defp prepare_markdown(_refresh, params, context, deadline) do
    input = Map.take(params, [:record, :image_handling])

    with {:ok, %{content: markdown}} <-
           execute(
             ConvertDocumentToMarkdown,
             input,
             context,
             deadline,
             :document_conversion_failed
           ),
         do: {:ok, markdown}
  end

  defp validate_chunk_count([]), do: {:error, :no_searchable_content}

  defp validate_chunk_count(chunks) when length(chunks) > @max_chunks,
    do: {:error, :too_many_chunks}

  defp validate_chunk_count(_chunks), do: :ok

  defp remaining_chunks(chunks, stored_chunks) do
    by_index = Map.new(chunks, &{&1.chunk_index, {&1.content, &1.section_path}})

    if Enum.all?(stored_chunks, fn {index, content, path} ->
         by_index[index] == {content, path}
       end) do
      stored = MapSet.new(stored_chunks, &elem(&1, 0))
      {committed, pending} = Enum.split_with(chunks, &MapSet.member?(stored, &1.chunk_index))
      {:ok, pending, Enum.map(committed, &outcome(&1, "already_stored", %{}))}
    else
      {:error, :chunk_layout_changed}
    end
  end

  defp start_params(storage, %{document_id: _id}, _source, _markdown), do: storage

  defp start_params(storage, _refresh, source, markdown),
    do: Map.merge(storage, %{record: source, markdown: markdown})

  defp process_batches([], state, _context, _deadline), do: state

  defp process_batches([batch | rest], state, context, deadline) do
    {state, stop} = process_batch(batch, state, context, deadline)

    if stop,
      do: stop_batches(rest, state, stop),
      else: process_batches(rest, state, context, deadline)
  end

  defp process_batch(batch, state, context, deadline) do
    input = %{texts: Enum.map(batch, & &1.embedding_input)}

    case execute(GenerateEmbeddings, input, context, deadline, :embedding_failed) do
      {:ok, %{results: embeddings}} ->
        {items, failures} = pair_embeddings(batch, embeddings)
        store_batch(items, add_results(state, failures), rate_limit(failures), context, deadline)

      {:error, reason} ->
        failed_batch(batch, state, reason)
    end
  end

  defp rate_limit(failures) do
    Enum.find_value(failures, fn
      %{error: error, retry_after_seconds: delay} -> %{error: error, retry_after_seconds: delay}
      _failure -> nil
    end)
  end

  defp pair_embeddings(batch, embeddings) do
    by_position = Map.new(embeddings, &{&1.index, &1})

    batch
    |> Enum.with_index(1)
    |> Enum.split_with(fn {_chunk, position} -> by_position[position].status == "ok" end)
    |> then(fn {successful, failures} ->
      items =
        Enum.map(successful, fn {chunk, position} ->
          embedding =
            by_position[position]
            |> Map.take([:vector, :model, :dimension])
            |> Map.put(:chunk_index, chunk.chunk_index)

          %{chunk: Map.delete(chunk, :embedding_input), embedding: embedding}
        end)

      failures =
        Enum.map(failures, fn {chunk, position} ->
          result = by_position[position]
          outcome(chunk, result.status, Map.take(result, [:error, :retry_after_seconds]))
        end)

      {items, failures}
    end)
  end

  defp store_batch([], state, stop, _context, _deadline), do: {state, stop}

  defp store_batch(items, state, stop, context, deadline) do
    input = Map.put(state.storage, :items, items)

    case execute(StoreEmbeddedChunks, input, context, deadline, :chunk_storage_failed) do
      {:ok, %{document_id: document_id, results: results}} ->
        state = %{
          state
          | document_id: document_id,
            storage: Map.drop(state.storage, [:record, :markdown])
        }

        {add_results(state, results), Enum.find_value(results, &terminal_storage_error/1) || stop}

      {:error, reason} ->
        failed_batch(Enum.map(items, & &1.chunk), state, reason)
    end
  end

  defp terminal_storage_error(%{error: error})
       when error in ["stale_refresh", "unauthorized", "embedding_configuration_changed"],
       do: %{error: error}

  defp terminal_storage_error(_result), do: nil

  defp failed_batch(batch, state, reason) do
    error = %{error: Atom.to_string(reason)}
    {add_results(state, Enum.map(batch, &outcome(&1, "error", error))), error}
  end

  defp add_results(state, results), do: %{state | results: results ++ state.results}

  defp stop_batches(batches, state, error) do
    results = for batch <- batches, chunk <- batch, do: outcome(chunk, "not_attempted", error)
    add_results(state, results)
  end

  defp outcome(chunk, status, extra),
    do: Map.merge(%{chunk_index: chunk.chunk_index, status: status}, extra)

  defp execute(action, input, context, deadline, fallback) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case ActionContract.execute(action, input, context,
             timeout: remaining,
             max_retries: 0,
             telemetry: :silent,
             trace_payload: false
           ) do
        {:ok, result} ->
          {:ok, result}

        {:error, %Jido.Action.Error.TimeoutError{}} ->
          {:error, :timeout}

        {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: reason}}}
        when is_atom(reason) ->
          {:error, reason}

        {:error, reason} when is_atom(reason) ->
          {:error, reason}

        _ ->
          {:error, fallback}
      end
    end
  end
end
