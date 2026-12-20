defmodule Zaq.Agent.RecordResultTransformerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Agent.RecordResultTransformer
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance

  test "model projection preserves v2 parent bindings and opaque revision attributes" do
    {:ok, record} =
      Provenance.seal(%Record{
        id: "source-1",
        kind: :file,
        parent_id: "parent-1",
        parent_ids: ["parent-1"],
        materialization_handle: "opaque-handle",
        attributes: %{
          "provider_record_id" => "native-1",
          "parent_revision" => "revision-1",
          "provider" => "disk",
          "config_id" => 42,
          "private" => "must-not-leak"
        }
      })

    assert {:ok, {:ok, %{record: projected}, []}} =
             RecordResultTransformer.project_tool_result(%{}, {:ok, %{record: record}, []}, %{})

    assert projected["parent_ids"] == record.parent_ids

    assert projected["attributes"] == %{
             "provider_record_id" => "native-1",
             "parent_revision" => "revision-1"
           }

    refute inspect(projected) =~ "must-not-leak"
    assert {:ok, rebuilt} = Zoi.parse(Record.zoi_type(), projected)
    assert Provenance.verify(rebuilt) == Provenance.verify(record)
  end

  property "model projections preserve source verification across parent sets and revisions" do
    check all(
            parents <- list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 6),
            revision <- string(:alphanumeric, min_length: 1),
            max_runs: 30
          ) do
      {:ok, record} =
        Provenance.seal(%Record{
          id: "source-1",
          kind: :file,
          parent_ids: parents,
          materialization_handle: "opaque-handle",
          attributes: %{"provider" => "disk", "config_id" => 42, "parent_revision" => revision}
        })

      assert {:ok, {:ok, projected, []}} =
               RecordResultTransformer.project_tool_result(%{}, {:ok, record, []}, %{})

      assert {:ok, rebuilt} = Zoi.parse(Record.zoi_type(), projected)
      assert Provenance.verify_source(rebuilt) == Provenance.verify_source(record)
      assert projected["parent_ids"] == parents
    end
  end

  test "projects signed records and permissions to the advertised minimum" do
    permission = %Record{
      id: "permission-1",
      kind: :permission,
      name: "Reader",
      attributes: %{"type" => "person", "target_id" => "7", "access_rights" => ["read"]}
    }

    record = %Record{
      id: "folder-1",
      kind: :folder,
      name: "Folder",
      parent_id: "parent-1",
      path: "parent-1/folder-1",
      permissions: [permission],
      attributes: %{"provider_record_id" => "provider-folder-1", "private" => "omitted"},
      provenance_ref: "prov_alias"
    }

    assert {:ok, {:ok, %{record: projected}, []}} =
             RecordResultTransformer.project_tool_result(
               %{},
               {:ok, %{record: record}, []},
               %{}
             )

    assert projected == %{
             "id" => "folder-1",
             "kind" => "folder",
             "name" => "Folder",
             "content" => nil,
             "parent_id" => "parent-1",
             "path" => "parent-1/folder-1",
             "mime_type" => nil,
             "size" => nil,
             "materialization_handle" => nil,
             "permissions" => [
               %{
                 "id" => "permission-1",
                 "kind" => "permission",
                 "name" => "Reader",
                 "attributes" => %{
                   "type" => "person",
                   "target_id" => "7",
                   "access_rights" => ["read"]
                 }
               }
             ],
             "attributes" => %{"provider_record_id" => "provider-folder-1"},
             "provenance_ref" => "prov_alias"
           }
  end

  test "leaves unsigned materialized records intact" do
    record = %Record{id: "file-1", kind: :file, content: "body"}

    assert {:ok, {:ok, %{record: ^record}, []}} =
             RecordResultTransformer.project_tool_result(
               %{},
               {:ok, %{record: record}, []},
               %{}
             )
  end
end
