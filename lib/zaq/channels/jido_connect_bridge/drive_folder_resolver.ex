defmodule Zaq.Channels.JidoConnectBridge.DriveFolderResolver do
  @moduledoc false

  alias Zaq.Contracts.{FolderPath, Record, RecordPage}

  @max_pages 20

  @spec resolve(String.t(), (String.t(), String.t() | nil ->
                               {:ok, RecordPage.t()} | {:error, term()})) ::
          {:ok, String.t()} | {:error, term()}
  def resolve(path, list) do
    with {:ok, segments} <- FolderPath.segments(path), do: resolve(segments, "/", list)
  end

  defp resolve([], parent, _list), do: {:ok, parent}

  defp resolve([name | rest] = segments, parent, list) do
    case find_folder(parent, name, list, nil, MapSet.new(), nil, true) do
      {:ok, folder} -> resolve(rest, folder.id, list)
      {:error, :destination_not_found} -> {:error, {:destination_not_found, parent, segments}}
      {:error, _} = error -> error
    end
  end

  defp find_folder(parent, name, list, cursor, cursors, candidate, all_visible?) do
    with {:ok, %RecordPage{records: records, pagination: pagination, stats: stats}} <-
           list.(parent, cursor),
         {:ok, matches} <- folder_matches(records, name, candidate) do
      all_visible? =
        all_visible? and match?(%{scanned: count} when count == length(records), stats)

      case next_page(pagination, cursors) do
        :complete ->
          finish_search(matches, all_visible?)

        {:next, next} ->
          find_folder(parent, name, list, next, MapSet.put(cursors, next), matches, all_visible?)

        {:error, _} = error ->
          error
      end
    else
      {:ok, _page} -> {:error, :invalid_listing_response}
      {:error, _} = error -> error
    end
  end

  defp next_page(%{truncated?: false, has_more?: false, cursor: nil}, _cursors), do: :complete

  defp next_page(%{truncated?: false, has_more?: true, cursor: next}, cursors)
       when is_binary(next) and next != "" do
    if MapSet.member?(cursors, next) or MapSet.size(cursors) + 1 >= @max_pages,
      do: {:error, :incomplete_destination_listing},
      else: {:next, next}
  end

  defp next_page(_pagination, _cursors), do: {:error, :incomplete_destination_listing}

  defp folder_matches(records, name, candidate) do
    matches =
      for %Record{kind: :folder, name: ^name} = folder <- records, do: folder

    folders = Enum.filter([candidate | matches], &match?(%Record{}, &1))

    case Enum.uniq_by(folders, & &1.id) do
      [] -> {:ok, fallback_candidate(records, name, candidate)}
      [%Record{id: id} = folder] when is_binary(id) and id != "" -> {:ok, folder}
      [_folder] -> {:error, :invalid_move_destination}
      _ -> {:error, :ambiguous_destination}
    end
  end

  defp fallback_candidate(records, name, candidate) do
    if candidate == :not_a_folder or Enum.any?(records, &match?(%Record{name: ^name}, &1)),
      do: :not_a_folder,
      else: nil
  end

  defp finish_search(%Record{} = folder, _all_visible?), do: {:ok, folder}
  defp finish_search(:not_a_folder, _all_visible?), do: {:error, :invalid_move_destination}
  defp finish_search(nil, true), do: {:error, :destination_not_found}
  defp finish_search(nil, false), do: {:error, :destination_unavailable}
end
