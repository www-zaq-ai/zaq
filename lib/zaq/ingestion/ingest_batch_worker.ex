defmodule Zaq.Ingestion.IngestBatchWorker do
  @moduledoc """
  Expands a Channels selection into one tracked ingestion job per unique file.
  """

  use Oban.Worker,
    queue: :ingestion,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args], states: :all]

  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Ingestion.{ChunkRefreshSource, IndexRequest, RecordSource}
  alias Zaq.Oban.JobTracking

  @max_entries 1_000
  @max_pages_per_folder 100
  @max_pages 1_000

  @impl Oban.Worker
  def perform(%Oban.Job{id: root_id}) do
    if JobTracking.sealed?(root_id), do: :ok, else: expand(root_id)
  end

  defp expand(root_id) do
    with %{"records" => inputs} = batch <- IndexRequest.read_input(root_id),
         {:ok, context} <- IndexRequest.batch_context(batch),
         {:ok, records} <- restore_records(inputs),
         state = %{files: %{}, folders: MapSet.new(), pages: 0},
         {:ok, %{files: files}} <- visit(records, state, context) do
      IndexRequest.publish_batch(root_id, files, batch, context)
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_index_document_input}
    end
  end

  defp restore_records(inputs) do
    Enum.reduce_while(inputs, {:ok, []}, fn input, {:ok, records} ->
      case IndexRequest.record(input) do
        {:ok, record} -> {:cont, {:ok, [record | records]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      error -> error
    end
  end

  defp visit(records, state, context) do
    Enum.reduce_while(records, {:ok, state}, fn record, {:ok, state} ->
      with {:ok, source} <- IndexRequest.validate_record(record),
           {:ok, state} <- visit_entry(record, source, state, context),
           true <- map_size(state.files) + MapSet.size(state.folders) <= @max_entries do
        {:cont, {:ok, state}}
      else
        false -> {:halt, {:error, :index_selection_too_large}}
        error -> {:halt, error}
      end
    end)
  end

  defp visit_entry(%Record{kind: :file} = record, source, state, _context) do
    files = Map.update(state.files, source, record, &prefer_materialized(&1, record))
    {:ok, %{state | files: files}}
  end

  defp visit_entry(%Record{kind: :folder}, source, state, context) do
    if MapSet.member?(state.folders, source) do
      {:ok, state}
    else
      with true <- map_size(state.files) + MapSet.size(state.folders) < @max_entries,
           {:ok, folder} <- RecordSource.fetch_source(source, context, :folder),
           :ok <- authorize_folder(folder, context) do
        state = %{state | folders: MapSet.put(state.folders, source)}
        visit_pages(folder, nil, MapSet.new(), state, context)
      else
        false -> {:error, :index_selection_too_large}
        error -> error
      end
    end
  end

  defp prefer_materialized(%Record{content: nil}, record), do: record
  defp prefer_materialized(record, _next), do: record

  defp authorize_folder(folder, %{watch_delivery: true}) do
    with {:ok, _owner} <- ChunkRefreshSource.owner(%{watch_record: folder}), do: :ok
  end

  defp authorize_folder(_folder, _context), do: :ok

  defp visit_pages(folder, cursor, seen_cursors, state, context) do
    with false <- MapSet.member?(seen_cursors, cursor),
         true <- MapSet.size(seen_cursors) < @max_pages_per_folder,
         true <- state.pages < @max_pages,
         {:ok, %RecordPage{records: records, pagination: pagination}} <-
           RecordSource.children_page(folder, context, cursor),
         {:ok, state} <- visit(records || [], %{state | pages: state.pages + 1}, context) do
      case pagination do
        %{has_more?: true, cursor: next} when is_binary(next) and next != "" ->
          visit_pages(folder, next, MapSet.put(seen_cursors, cursor), state, context)

        %{has_more?: true} ->
          {:error, :invalid_index_page}

        _ ->
          {:ok, state}
      end
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_index_page}
    end
  end
end
