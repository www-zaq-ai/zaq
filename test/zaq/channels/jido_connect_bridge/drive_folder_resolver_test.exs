defmodule Zaq.Channels.JidoConnectBridge.DriveFolderResolverTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Channels.JidoConnectBridge.DriveFolderResolver
  alias Zaq.Contracts.{Record, RecordPage}

  property "only an exact folder name can resolve across pages" do
    check all(
            name <- string(:alphanumeric, min_length: 1, max_length: 20),
            prefix <- integer(1..12)
          ) do
      exact = %Record{kind: :folder, id: "exact", name: name}

      pages =
        for index <- 1..prefix, into: %{} do
          near_match = %Record{kind: :folder, id: "near", name: name <> "-copy"}
          cursor = if index == 1, do: nil, else: to_string(index)
          {cursor, page([near_match], to_string(index + 1))}
        end

      pages = Map.put(pages, to_string(prefix + 1), page([exact]))
      list = fn "/", cursor -> {:ok, Map.fetch!(pages, cursor)} end

      assert {:ok, "exact"} = DriveFolderResolver.resolve(name, list)
    end
  end

  test "a candidate on the first page cannot authorize a move beyond the page limit" do
    list = fn
      "/", nil -> {:ok, page([%Record{kind: :folder, id: "found", name: "Target"}], "2")}
      "/", cursor -> {:ok, page([], to_string(String.to_integer(cursor) + 1))}
    end

    assert {:error, :incomplete_destination_listing} =
             DriveFolderResolver.resolve("Target", list)
  end

  defp page(records, cursor \\ nil) do
    %RecordPage{
      resource_type: :item,
      records: records,
      pagination: %{cursor: cursor, has_more?: not is_nil(cursor), truncated?: false},
      stats: %{scanned: length(records), returned: length(records)}
    }
  end
end
