defmodule Zaq.Ingestion.ChunkPreparationTest do
  use ExUnit.Case, async: true

  alias Zaq.Ingestion.ChunkPreparation

  test "rejects requests without content" do
    assert ChunkPreparation.prepare(%{format: "text"}, %{}) == {:error, :invalid_content}
  end
end
