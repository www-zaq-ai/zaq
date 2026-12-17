defmodule Zaq.Ingestion.ChunkLanguagesTest do
  use Zaq.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Ingestion.{Chunk, ChunkLanguages, Document}
  alias Zaq.Ingestion.Supervisor, as: IngestionSupervisor
  alias Zaq.Repo

  describe "list/0 when the inventory process is absent" do
    setup do
      if Process.whereis(ChunkLanguages) do
        assert :ok = Supervisor.terminate_child(IngestionSupervisor, ChunkLanguages)

        on_exit(fn ->
          assert {:ok, _pid} = Supervisor.restart_child(IngestionSupervisor, ChunkLanguages)
        end)
      end

      assert Process.whereis(ChunkLanguages) == nil
      :ok
    end

    test "reads distinct persisted languages without an inventory process" do
      :ok = Chunk.create_table(1536)
      source = "language-uncached-#{System.unique_integer([:positive])}"
      assert {:ok, document} = Document.create(%{source: source})

      for {index, content, language} <- [
            {1, "guten Tag", "german"},
            {2, "bonjour", "french"},
            {3, "salut", "french"}
          ] do
        assert {:ok, _chunk} =
                 Chunk.create(%{
                   document_id: document.id,
                   chunk_index: index,
                   content: content,
                   language: language
                 })
      end

      assert ChunkLanguages.list() == ["french", "german"]
    end

    test "returns an empty inventory before the chunks table exists" do
      Repo.query!(
        "ALTER TABLE IF EXISTS public.chunks RENAME TO chunk_languages_test_hidden_chunks"
      )

      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('public.chunks')")
      assert ChunkLanguages.list() == []
    end

    test "raises a diagnostic if the chunks table probe fails" do
      assert {:error, :probe_checked} =
               Repo.transaction(fn ->
                 assert {:error, %Postgrex.Error{postgres: %{code: :division_by_zero}}} =
                          Repo.query("SELECT 1 / 0")

                 assert_raise RuntimeError, ~r/^Cannot discover chunk languages: .*25P02/s, fn ->
                   ChunkLanguages.list()
                 end

                 Repo.rollback(:probe_checked)
               end)

      assert %{rows: [[1]]} = Repo.query!("SELECT 1")
    end
  end

  test "globally discovers persisted languages and invalidates after writes and deletion" do
    Chunk.create_table(1536)

    if is_nil(Process.whereis(ChunkLanguages)) do
      pid = start_supervised!(ChunkLanguages)
      Sandbox.allow(Zaq.Repo, self(), pid)
    end

    ChunkLanguages.invalidate()
    assert ChunkLanguages.list() == []

    {:ok, document} =
      Document.create(%{source: "language-cache-#{System.unique_integer([:positive])}"})

    assert {:ok, _} =
             Chunk.create(%{
               document_id: document.id,
               chunk_index: 1,
               content: "bonjour",
               language: "french"
             })

    assert "french" in ChunkLanguages.list()

    Chunk.delete_by_document(document.id)
    refute "french" in ChunkLanguages.list()
  end

  test "serves cached languages until explicit invalidation" do
    Chunk.create_table(1536)

    pid = Process.whereis(ChunkLanguages) || start_supervised!(ChunkLanguages)
    Sandbox.allow(Repo, self(), pid)

    {:ok, document} =
      Document.create(%{source: "language-cache-hit-#{System.unique_integer([:positive])}"})

    assert {:ok, chunk} =
             Chunk.create(%{
               document_id: document.id,
               chunk_index: 1,
               content: "bonjour",
               language: "french"
             })

    ChunkLanguages.invalidate()
    _ = :sys.get_state(pid)
    assert "french" in ChunkLanguages.list()

    Repo.update_all(from(c in Chunk, where: c.id == ^chunk.id), set: [language: "german"])

    assert "french" in ChunkLanguages.list()
    refute "german" in ChunkLanguages.list()

    ChunkLanguages.invalidate()
    _ = :sys.get_state(pid)
    assert "german" in ChunkLanguages.list()
    refute "french" in ChunkLanguages.list()
  end
end
