defmodule Zaq.Channels.GoogleDrivePermissionsTest do
  use ExUnit.Case, async: true

  alias Zaq.Channels.JidoConnectBridge.GoogleDrivePermissions
  alias Zaq.Contracts.{Record, RecordPage}

  defp permission(id, attrs \\ %{}) do
    %Record{
      id: id,
      kind: :permission,
      attributes: %{"role" => "reader"},
      raw: Map.merge(%{permission_id: id, deleted?: false}, attrs)
    }
  end

  defp page(records, cursor \\ nil) do
    %RecordPage{
      resource_type: :permission,
      records: records,
      pagination: %{
        cursor: cursor,
        has_more?: cursor != nil,
        truncated?: false
      }
    }
  end

  test "identical duplicates are deduplicated, but contradictory facts fail closed" do
    same = permission("reader")

    assert {:ok, [^same]} =
             GoogleDrivePermissions.collect("file", fn _ -> {:ok, page([same, same])} end)

    assert {:error, :source_permissions_unavailable} =
             GoogleDrivePermissions.collect("file", fn _ ->
               {:ok, page([same, permission("reader", %{deleted?: true})])}
             end)
  end

  test "a permission page containing a record of another kind is unavailable" do
    file_record = %{permission("file-id") | kind: :file}

    assert {:error, :source_permissions_unavailable} =
             GoogleDrivePermissions.collect("file", fn _ ->
               {:ok, page([permission("reader"), file_record])}
             end)
  end

  test "a successful empty explicit page is loaded, but a malformed page is not" do
    assert {:ok, []} = GoogleDrivePermissions.collect("file", fn _ -> {:ok, page([])} end)

    for invalid <- [
          page([], ""),
          %{page([]) | pagination: %{cursor: "x", has_more?: false, truncated?: false}},
          %{page([]) | pagination: %{cursor: nil, has_more?: true, truncated?: false}},
          %{page([]) | pagination: %{cursor: nil, has_more?: false, truncated?: true}}
        ] do
      assert {:error, :source_permissions_unavailable} =
               GoogleDrivePermissions.collect("file", fn _ -> {:ok, invalid} end)
    end
  end

  test "nil or non-list page records are malformed, not a permission limit" do
    for records <- [nil, %{}, :invalid] do
      assert {:error, :source_permissions_unavailable} =
               GoogleDrivePermissions.collect("file", fn _ -> {:ok, page(records)} end)
    end
  end

  test "repeated and cyclic cursors fail without a partial snapshot" do
    for tokens <- [["one", "one"], ["one", "two", "one"]] do
      assert {:error, :source_permissions_unavailable} =
               GoogleDrivePermissions.collect("file", fn params ->
                 next =
                   Enum.at(
                     tokens,
                     if(params[:page_token],
                       do: Enum.find_index(tokens, &(&1 == params[:page_token])) + 1,
                       else: 0
                     )
                   )

                 {:ok, page([permission("reader")], next)}
               end)
    end
  end

  test "stops at 100 pages rather than returning a partial loaded list" do
    assert {:error, :source_permissions_limit} =
             GoogleDrivePermissions.collect("file", fn params ->
               next =
                 if params[:page_token], do: String.to_integer(params.page_token) + 1, else: 1

               {:ok, page([permission("reader")], Integer.to_string(next))}
             end)
  end

  test "rejects an oversized provider page instead of claiming a bounded snapshot" do
    assert {:error, :source_permissions_limit} =
             GoogleDrivePermissions.collect("file", fn _ ->
               {:ok, page(Enum.map(1..101, &permission(Integer.to_string(&1))))}
             end)
  end

  test "deleted and expired grants are never returned as live permissions" do
    expired = permission("old", %{expiration_time: "2020-01-01T00:00:00Z"})
    deleted = permission("removed", %{deleted?: true})
    active = permission("active")

    assert {:ok, [^active]} =
             GoogleDrivePermissions.collect("file", fn _ ->
               {:ok, page([expired, deleted, active])}
             end)
  end
end
