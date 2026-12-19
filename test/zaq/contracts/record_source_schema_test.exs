defmodule Zaq.Contracts.RecordSourceSchemaTest do
  use ExUnit.Case, async: true

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance

  test "tool schema advertises v2 bindings without adding legacy required fields" do
    schema = Zoi.JSONSchema.encode(Record.zoi_type())

    assert Map.has_key?(schema.properties, :parent_ids)
    assert Map.has_key?(schema.properties, :materialization_handle)
    assert Map.has_key?(schema.properties.attributes.properties, :parent_revision)

    assert Enum.sort(schema.required) ==
             Enum.sort([:id, :kind, :parent_id, :permissions, :attributes, :provenance_ref])
  end

  test "tool conversion preserves signed parents, handle and opaque source attributes" do
    for revision <- ["revision-1", %{"provider_generation" => 4}] do
      {:ok, sealed} = Provenance.seal(record(revision))
      params = sealed |> Jason.encode!() |> Jason.decode!()

      assert {:ok, rebuilt} = Zoi.parse(Record.zoi_type(), params)
      assert rebuilt.parent_ids == sealed.parent_ids
      assert rebuilt.materialization_handle == sealed.materialization_handle
      assert Jason.decode!(Jason.encode!(rebuilt.attributes)) == sealed.attributes
      assert Provenance.verify(rebuilt) == Provenance.verify(sealed)
    end
  end

  test "advertising optional bindings never allows removing signed v2 facts" do
    {:ok, sealed} = Provenance.seal(record("revision-1"))
    params = sealed |> Jason.encode!() |> Jason.decode!()

    for key <- ["parent_ids", "materialization_handle"] do
      assert {:error, _errors} = Zoi.parse(Record.zoi_type(), Map.delete(params, key))
    end

    altered = update_in(params["attributes"], &Map.delete(&1, "parent_revision"))
    assert {:error, _errors} = Zoi.parse(Record.zoi_type(), altered)
  end

  defp record(revision) do
    %Record{
      id: "source-record",
      kind: :file,
      parent_id: "parent-record",
      parent_ids: ["parent-record"],
      materialization_handle: "opaque-source-handle",
      attributes: %{
        "provider_record_id" => "provider-record",
        "parent_revision" => revision,
        "provider" => "disk",
        "config_id" => 42,
        "unrecognized_provider_metadata" => %{"retained" => true}
      }
    }
  end
end
