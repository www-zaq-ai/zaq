defmodule Zaq.Ingestion.ChunkRefreshSourceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Ingestion.ChunkRefreshSource

  test "a missing record never resolves a refresh source" do
    assert ChunkRefreshSource.identity(nil) == {:error, :invalid_source_record}
    assert ChunkRefreshSource.source_key(nil) == {:error, :invalid_source_record}
  end

  property "non-map records cannot establish source identity or a canonical key" do
    check all(
            record <-
              StreamData.one_of([
                StreamData.integer(),
                StreamData.string(:printable, max_length: 24),
                StreamData.list_of(StreamData.integer(), max_length: 4),
                StreamData.tuple({StreamData.constant(:record), StreamData.integer()})
              ]),
            max_runs: 50
          ) do
      assert ChunkRefreshSource.identity(record) == {:error, :invalid_source_record}
      assert ChunkRefreshSource.source_key(record, :file) == {:error, :invalid_source_record}
    end
  end
end
