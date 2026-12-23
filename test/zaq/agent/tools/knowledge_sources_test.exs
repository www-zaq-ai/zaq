defmodule Zaq.Agent.Tools.KnowledgeSourcesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Agent.Tools.KnowledgeSources

  test "source identities are returned regardless of content accessibility" do
    assert KnowledgeSources.from_chunks([
             %{"source" => "public.md", "content" => "text"},
             %{"source" => "private.md", "content" => "You don't have access to this chunk."},
             %{"source" => "public.md"},
             %{"source" => ""},
             %{}
           ]) == [%{"path" => "public.md"}, %{"path" => "private.md"}]
  end

  property "sources preserve first occurrence order without duplicates" do
    check all(paths <- list_of(string(:alphanumeric, min_length: 1, max_length: 30))) do
      expected = paths |> Enum.uniq() |> Enum.map(&%{"path" => &1})
      assert KnowledgeSources.from_chunks(Enum.map(paths, &%{"source" => &1})) == expected
    end
  end
end
