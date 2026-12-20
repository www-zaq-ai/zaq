defmodule Zaq.Ingestion.ExternalSourceCoordinatesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.ExternalSource

  property "persisted provider source coordinates round-trip without splitting native paths" do
    check all(
            provider <- member_of(["disk", "google_drive"]),
            config <- integer(1..100_000),
            segments <-
              list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 5)
          ) do
      native = Enum.join(segments, "/")

      record = %Record{
        id: native,
        kind: :file,
        attributes: %{"provider" => provider, "config_id" => config}
      }

      assert ExternalSource.parse_source(ExternalSource.source(record)) ==
               {:ok, %{provider: provider, config_id: to_string(config), file_id: native}}
    end
  end

  test "invalid external coordinates are distinct from ordinary legacy sources" do
    for value <- [
          "data_source/disk",
          "data_source/disk//id",
          "data_source//1/id",
          "data_source/disk/1/"
        ] do
      assert {:error, :invalid_source_reference} = ExternalSource.parse_source(value)
    end

    for value <- [nil, "", "docs/report.md", "report.md"] do
      assert {:error, :not_external_source} = ExternalSource.parse_source(value)
    end
  end
end
