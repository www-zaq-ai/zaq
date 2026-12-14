defmodule Zaq.Agent.Tools.DataSource.MoveDocument do
  @moduledoc """
  Moves a signed file or folder to a folder in the same data source.

  Supply a destination Record or a human-readable path. A path of `/` selects
  the source root. Path resolution follows ListDocuments cursors and rejects
  ambiguous names, incomplete listings, and inaccessible folders.
  """

  use Zaq.Engine.Workflows.Action,
    name: "move_document",
    description: "Move a file or folder without changing its name or content.",
    schema:
      Zoi.object(%{
        record: Zaq.Contracts.Record.zoi_type(description: "Signed file or folder to move"),
        destination_record:
          Zaq.Contracts.Record.zoi_type(description: "Signed destination folder")
          |> Zoi.optional(),
        destination_path:
          Zoi.string(description: "Human-readable folder path or slash for the source root")
          |> Zoi.optional()
      }),
    output_schema:
      Zoi.object(%{
        record: Zaq.Contracts.Record.zoi_type(description: "Updated record after the move")
      })

  alias Jido.Action.Error, as: ActionError
  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.{ActionContract, DataSourceTool, Error}
  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance

  @max_depth 16
  @max_pages 20

  @impl Jido.Action
  def on_before_validate_params(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  @impl Jido.Action
  def on_after_validate_params(params) do
    with true <- Map.keys(params) -- [:record, :destination_record, :destination_path] == [],
         :ok <- validate_destination(params) do
      {:ok, params}
    else
      _ -> {:error, ActionError.validation_error("Supply exactly one destination folder or path")}
    end
  end

  @impl Jido.Action
  def run(%{record: %Record{} = record} = params, context) do
    result =
      with :ok <- validate_destination(params),
           {:ok, claims} <- Provenance.verify(record),
           {:ok, destination} <- resolve_destination(params, claims, context) do
        DataSourceTool.dispatch_response(
          :data_source_move_file,
          %{record: record, destination: destination},
          context
        )
      end

    case result do
      {:ok, %{record: %Record{}} = payload} -> {:ok, payload}
      {:error, reason} -> move_error(reason)
      _ -> move_error(:invalid_move_response)
    end
  end

  def run(_params, _context), do: move_error(:record_required)

  defp validate_destination(%{destination_record: %Record{kind: :folder}} = params)
       when not is_map_key(params, :destination_path), do: :ok

  defp validate_destination(%{destination_path: path} = params)
       when is_binary(path) and not is_map_key(params, :destination_record), do: :ok

  defp validate_destination(_params), do: {:error, :invalid_move_destination}

  defp resolve_destination(%{destination_record: record}, _claims, _context), do: {:ok, record}
  defp resolve_destination(%{destination_path: "/"}, _claims, _context), do: {:ok, :root}

  defp resolve_destination(%{destination_path: path}, claims, context) do
    with {:ok, segments} <- path_segments(path),
         {:ok, listing} <- source_listing(claims, context) do
      resolve_segments(segments, listing, :root, context)
    end
  end

  defp resolve_segments([], _listing, parent, _context), do: {:ok, parent}

  defp resolve_segments([name | rest], listing, parent, context) do
    params = Map.put(listing, :path, folder_path(parent, listing.provider))

    with {:ok, folder} <- find_folder(params, name, context, MapSet.new(), nil) do
      resolve_segments(rest, listing, folder, context)
    end
  end

  defp path_segments(path) do
    segments = path |> String.trim_leading("/") |> String.split("/")

    if length(segments) <= @max_depth and
         Enum.all?(segments, &(String.trim(&1) not in ["", ".", ".."])) do
      {:ok, segments}
    else
      {:error, :invalid_destination_path}
    end
  end

  defp source_listing(
         %{"provider" => "disk", "config_id" => config, "provider_record_id" => id},
         context
       ) do
    request = %{provider: "disk", params: %{"config_id" => config, "file_id" => id}}

    case DataSourceTool.dispatch_response(:data_source_get_file, request, context) do
      {:ok, %{record: %Record{attributes: %{"volume" => volume}}}} when is_binary(volume) ->
        {:ok, %{provider: "disk", config_id: config, scope_id: volume}}

      {:error, _} = error ->
        error

      _ ->
        {:error, :missing_source_scope}
    end
  end

  defp source_listing(%{"provider" => "google_drive", "config_id" => config}, _context),
    do: {:ok, %{provider: "google_drive", config_id: config}}

  defp source_listing(_claims, _context), do: {:error, :unsupported}

  defp folder_path(:root, _provider), do: "/"

  defp folder_path(%Record{path: path, attributes: %{"volume" => volume}}, "disk"),
    do: Path.join(volume, path)

  defp folder_path(%Record{id: id}, _provider), do: id

  defp find_folder(params, name, context, cursors, previous) do
    with {:ok, %RecordPage{} = page} <-
           ActionContract.execute(ListDocuments, params, context, timeout: 0, max_retries: 0),
         {:ok, candidate} <- match_folder(page.records, name, previous) do
      continue_listing(page.pagination, params, name, context, cursors, candidate)
    else
      {:ok, _other} -> {:error, :incomplete_destination_listing}
      {:error, _} = error -> error
    end
  end

  defp match_folder(records, name, previous) do
    Enum.reduce_while(records, {:ok, previous}, fn
      %Record{kind: :folder, name: ^name} = folder, {:ok, nil} ->
        {:cont, {:ok, folder}}

      %Record{kind: :folder, name: ^name, id: id}, {:ok, %Record{id: previous_id}}
      when id != previous_id ->
        {:halt, {:error, :ambiguous_destination}}

      _record, result ->
        {:cont, result}
    end)
  end

  defp continue_listing(pagination, params, name, context, cursors, candidate) do
    case pagination do
      %{truncated?: true} ->
        {:error, :incomplete_destination_listing}

      %{cursor: cursor, has_more?: true} when is_binary(cursor) and cursor != "" ->
        if MapSet.member?(cursors, cursor) or MapSet.size(cursors) + 1 >= @max_pages do
          {:error, :incomplete_destination_listing}
        else
          find_folder(
            Map.put(params, :cursor, cursor),
            name,
            context,
            MapSet.put(cursors, cursor),
            candidate
          )
        end

      %{cursor: nil, has_more?: false} ->
        if candidate, do: {:ok, candidate}, else: {:error, :destination_not_found}

      _ ->
        {:error, :incomplete_destination_listing}
    end
  end

  defp move_error(reason) do
    {:error,
     ActionError.execution_error("Document move failed: #{Error.format(reason)}", %{
       reason: reason,
       retry: false
     })}
  end
end
