defmodule Zaq.Ingestion.EmbeddingGenerationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Ingestion.EmbeddingGeneration

  test "rejects invalid request shapes and oversized batches" do
    requests = [
      nil,
      %{},
      %{texts: "valid"},
      %{texts: []},
      %{texts: ["valid" | :invalid_tail]},
      %{texts: List.duplicate("valid", 17)}
    ]

    for request <- requests do
      assert EmbeddingGeneration.generate(request) == {:error, :invalid_embedding_text},
             "expected rejection for request: #{inspect(request)}"
    end
  end

  test "rejects a mixed batch containing a non-binary" do
    assert EmbeddingGeneration.generate(%{texts: ["first", 42, "last"]}) ==
             {:error, :invalid_embedding_text}
  end

  property "any non-binary member invalidates an otherwise valid batch" do
    invalid_member =
      StreamData.one_of([
        StreamData.integer(),
        StreamData.boolean(),
        StreamData.member_of([nil, :invalid, %{}, [], {"text"}, <<1::1>>])
      ])

    valid_neighbors =
      StreamData.list_of(
        StreamData.string(:alphanumeric, min_length: 1, max_length: 12),
        max_length: 7
      )

    check all(
            invalid <- invalid_member,
            prefix <- valid_neighbors,
            suffix <- valid_neighbors
          ) do
      request = %{texts: prefix ++ [invalid] ++ suffix}

      assert EmbeddingGeneration.generate(request) == {:error, :invalid_embedding_text}
    end
  end
end
