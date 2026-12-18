defmodule Zaq.Ingestion.TemporaryMaterializationStoreTest do
  use ExUnit.Case, async: true

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.TemporaryMaterializationStore

  test "stages exact text and binary bytes with their converter extension, then cleans up" do
    for {extension, bytes} <- [{".md", "# Temp"}, {".pdf", <<1, 2, 3>>}] do
      root =
        TemporaryMaterializationStore.with_original(
          record("download"),
          bytes,
          extension,
          fn stored ->
            assert File.read!(stored.absolute_path) == bytes
            assert Path.extname(stored.absolute_path) == extension
            assert String.contains?(stored.root_path, "zaq_temporary_materializations")
            stored.root_path
          end
        )

      refute File.exists?(root)
    end
  end

  test "scoped staging keeps files private and cleans up converter output on failure" do
    assert {:error, :conversion_failed} =
             TemporaryMaterializationStore.with_original(
               record("bad-pdf"),
               "PDF",
               ".pdf",
               fn stored ->
                 assert Bitwise.band(File.stat!(stored.root_path).mode, 0o777) == 0o700
                 assert File.read!(stored.absolute_path) == "PDF"
                 File.write!(Path.join(stored.root_path, "partial.md"), "unfinished")
                 send(self(), {:staged, stored.root_path})
                 {:error, :conversion_failed}
               end
             )

    assert_received {:staged, root}
    refute File.exists?(root)
  end

  defp record(id) do
    %Record{
      id: id,
      name: id,
      kind: :file,
      attributes: %{"provider" => "test", "config_id" => "1"}
    }
  end
end
