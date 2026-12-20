defmodule Zaq.Channels.JidoConnectBridge.GoogleDrivePermissions do
  @moduledoc """
  Collects a complete, bounded Google Drive target permission snapshot from
  `permissions.list` pages. No partial snapshot is returned on provider failure.
  """

  alias Zaq.Contracts.{Record, RecordPage}

  @max_pages 100
  @max_permissions 10_000
  @page_size 100
  @fields Jido.Connect.Google.Drive.Fields.permission_list()

  @spec collect(String.t(), (map() -> {:ok, RecordPage.t()} | {:error, term()})) ::
          {:ok, [Record.t()]}
          | {:error, :source_permissions_unavailable | :source_permissions_limit}
  def collect(native_id, read_page) when is_binary(native_id) and is_function(read_page, 1) do
    params = %{
      file_id: native_id,
      page_size: @page_size,
      supports_all_drives: true,
      fields: @fields
    }

    collect_page(params, read_page, %{}, MapSet.new(), 0)
  end

  defp collect_page(_params, _read_page, _permissions, _seen, @max_pages),
    do: {:error, :source_permissions_limit}

  defp collect_page(params, read_page, permissions, seen, pages) do
    with {:ok, %RecordPage{resource_type: :permission, records: records, pagination: pagination}} <-
           read_page.(params),
         :ok <- check_page_size(records),
         {:ok, next_permissions} <- merge_permissions(permissions, records),
         :ok <- check_size(next_permissions),
         {:ok, cursor} <- next_cursor(pagination, params, seen) do
      if cursor do
        collect_page(
          Map.put(params, :page_token, cursor),
          read_page,
          next_permissions,
          MapSet.put(seen, cursor),
          pages + 1
        )
      else
        {:ok,
         next_permissions
         |> Map.values()
         |> Enum.filter(fn record -> permission_active?(record.raw) == {:ok, true} end)
         |> Enum.sort_by(& &1.id)}
      end
    else
      {:error, :source_permissions_limit} = error -> error
      _ -> {:error, :source_permissions_unavailable}
    end
  end

  defp merge_permissions(permissions, records) when is_list(records) do
    Enum.reduce_while(records, {:ok, permissions}, fn
      %Record{kind: :permission, id: id, raw: raw} = record, {:ok, acc}
      when is_binary(id) and id != "" and is_map(raw) ->
        case permission_active?(raw) do
          {:ok, _active?} ->
            merge_permission(acc, id, record)

          :error ->
            {:halt, {:error, :source_permissions_unavailable}}
        end

      _, _ ->
        {:halt, {:error, :source_permissions_unavailable}}
    end)
  end

  defp merge_permission(permissions, id, record) do
    case Map.fetch(permissions, id) do
      :error -> {:cont, {:ok, Map.put(permissions, id, record)}}
      {:ok, ^record} -> {:cont, {:ok, permissions}}
      {:ok, _different} -> {:halt, {:error, :source_permissions_unavailable}}
    end
  end

  defp permission_active?(raw) do
    deleted = Map.get(raw, :deleted?, Map.get(raw, "deleted", false))
    expiration = Map.get(raw, :expiration_time, Map.get(raw, "expirationTime"))

    case {deleted, expiration} do
      {true, _} ->
        {:ok, false}

      {false, nil} ->
        {:ok, true}

      {false, value} when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, date, _offset} -> {:ok, DateTime.compare(date, DateTime.utc_now()) == :gt}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp check_size(permissions) when map_size(permissions) <= @max_permissions, do: :ok
  defp check_size(_), do: {:error, :source_permissions_limit}

  defp check_page_size(records) when is_list(records) and length(records) <= @page_size, do: :ok
  defp check_page_size(records) when is_list(records), do: {:error, :source_permissions_limit}
  defp check_page_size(_), do: {:error, :source_permissions_unavailable}

  defp next_cursor(%{cursor: nil, has_more?: false, truncated?: false}, _params, _seen),
    do: {:ok, nil}

  defp next_cursor(%{cursor: cursor, has_more?: true, truncated?: false}, params, seen)
       when is_binary(cursor) and cursor != "" do
    if cursor == Map.get(params, :page_token) or MapSet.member?(seen, cursor),
      do: {:error, :source_permissions_unavailable},
      else: {:ok, cursor}
  end

  defp next_cursor(_, _, _), do: {:error, :source_permissions_unavailable}
end
