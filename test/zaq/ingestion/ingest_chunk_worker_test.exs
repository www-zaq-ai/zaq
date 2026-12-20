defmodule Zaq.Ingestion.IngestChunkWorkerTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Ecto.Query

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    Chunk,
    ChunkRefresh,
    Document,
    IndexRequest,
    IngestChunkJob,
    IngestChunkWorker,
    IngestJob
  }

  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  setup do
    SystemConfigFixtures.seed_embedding_config()
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    {:ok, context: context}
  end

  test "a refresh that wins during embedding still fences the write", %{context: context} do
    {attempt, record, [child]} = prepare_job(context)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      assert {:ok, _} = ChunkRefresh.reserve(Ecto.UUID.generate(), record, context)
      Req.Test.json(conn, OpenAIStub.embedding_response(1536))
    end)

    assert {:cancel, :stale_refresh} = perform(child)
    assert Repo.get!(IngestJob, attempt).status == "failed"
    refute Document.get_by_source("data_source/fixture/fixture/file")
  end

  test "returns the rate-limit delay and retains the pending chunk", %{context: context} do
    {_attempt, _record, [child]} = prepare_job(context)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn |> Plug.Conn.put_resp_header("retry-after", "7") |> Plug.Conn.send_resp(429, "")
    end)

    assert {:snooze, 7} = perform(child)
    assert Repo.get!(Oban.Job, child.id).state == "available"
    assert chunk(child).error == nil
  end

  test "stores prepared Markdown above the standalone limit", %{context: context} do
    :ok = Chunk.create_table(1536)
    {attempt, record, [child]} = prepare_job(context)
    job = Repo.get!(IngestJob, attempt)
    markdown = String.duplicate("Prepared searchable text.\n", 215_000)
    assert byte_size(markdown) > 5 * 1024 * 1024

    assert :ok =
             IndexRequest.replace_input(job.root_job_id, %{
               "record" => IndexRequest.input_metadata(record),
               "markdown" => markdown
             })

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(1536))
    end)

    assert %{success: 1, snoozed: 0} = Oban.drain_queue(queue: child.queue)
    assert %Document{content: ^markdown} = Document.get_by_source(job.file_path)
  end

  test "an aborted parent fences queued chunks", %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)
    assert {:ok, _} = Ingestion.cancel_job(attempt)
    assert {:cancel, :job_terminal} = perform(child)
  end

  test "cancelling while embedding prevents the queued chunk from writing", %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      assert {:ok, _} = Ingestion.cancel_job(attempt)
      Req.Test.json(conn, OpenAIStub.embedding_response(1536))
    end)

    assert {:cancel, :job_terminal} = perform(child)
    refute Document.get_by_source("data_source/fixture/fixture/file")
    assert Repo.get!(Oban.Job, child.id).state == "cancelled"
  end

  test "rejects a foreign chunk ID without mutating either job", %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)
    {other_id, _record, [other]} = prepare_job(context, "other")
    args = Map.put(child.args, "chunk_job_id", other.args["chunk_job_id"])

    assert {:cancel, :not_found} = perform(%{child | args: args})
    assert Repo.get!(IngestJob, attempt).status == "processing"
    assert Repo.get!(IngestJob, other_id).status == "processing"
    assert Repo.get!(Oban.Job, child.id).state == "available"
    assert Repo.get!(Oban.Job, other.id).state == "available"
    assert chunk(child).error == nil
    assert chunk(other).error == nil
  end

  test "rejects old queued chunks instead of opening a filesystem path", %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)
    old = %{child | args: Map.put(child.args, "version", 1)}

    assert {:cancel, :unsupported_job_version} = perform(old)
    assert %{status: "failed", error: error} = Repo.get!(IngestJob, attempt)
    assert error =~ "enqueue the document again"
  end

  test "ignores a queued chunk without its parent ID", %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)

    assert {:cancel, :unsupported_job_version} =
             perform(%{child | args: Map.delete(child.args, "job_id")})

    parent = Repo.get!(IngestJob, attempt)
    assert parent.status == "processing"
    assert parent.error == nil
    assert parent.document_id == nil
    assert Repo.get!(Oban.Job, child.id).state == "available"
    assert chunk(child).indexed_at == nil
    assert chunk(child).error == nil
    refute Document.get_by_source(parent.file_path)
  end

  property "rejects prepared input missing required fields for bounded missing-key sets",
           %{context: context} do
    {attempt, _record, [child]} = prepare_job(context)
    parent = Repo.get!(IngestJob, attempt)
    prepared = IndexRequest.read_input(parent.root_job_id)
    assert is_map(prepared)
    assert Map.has_key?(prepared, "record")
    assert Map.has_key?(prepared, "markdown")

    assert :ok =
             IndexRequest.replace_input(parent.root_job_id, Map.delete(prepared, "markdown"))

    assert {:error, :invalid_index_document_input} = perform(child)
    assert %{error: "invalid_index_document_input", indexed_at: nil} = chunk(child)

    chunk(child)
    |> Ecto.Changeset.change(error: nil)
    |> Repo.update!()

    check all(
            missing_keys <-
              member_of([["markdown"], ["record"], ["record", "markdown"]]),
            extra <- string(:alphanumeric, max_length: 6),
            max_runs: 12
          ) do
      payload = prepared |> Map.drop(missing_keys) |> Map.put("extra", extra)
      assert :ok = IndexRequest.replace_input(parent.root_job_id, payload)

      assert {:error, :invalid_index_document_input} = perform(child)
      reloaded = Repo.get!(IngestJob, attempt)
      assert reloaded.status == "processing"
      assert reloaded.error == nil
      assert reloaded.document_id == nil
      assert %{state: "available"} = Repo.get!(Oban.Job, child.id)
      assert %{error: "invalid_index_document_input", indexed_at: nil} = chunk(child)
      refute Document.get_by_source(parent.file_path)

      chunk(child)
      |> Ecto.Changeset.change(error: nil)
      |> Repo.update!()
    end
  end

  test "fails the parent when the provider returns a vector with the wrong dimension", %{
    context: context
  } do
    {attempt, _record, [child]} = prepare_job(context)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(2))
    end)

    assert {:cancel, :fatal_error} = perform(child)
    parent = Repo.get!(IngestJob, attempt)
    assert parent.status == "failed"
    assert %DateTime{} = parent.completed_at

    assert parent.error ==
             "Embedding dimension mismatch — the AI model configuration may have changed."

    assert Repo.get!(Oban.Job, child.id).state == "cancelled"
    assert chunk(child).error == nil
    assert chunk(child).indexed_at == nil
    assert parent.ingested_chunks == 0
    assert parent.failed_chunks == 1
    assert parent.failed_chunk_indices == [chunk(child).chunk_index]
    refute Document.get_by_source(parent.file_path)
  end

  defp prepare_job(context, id \\ "file") do
    {:ok, record} =
      Provenance.seal(
        %Record{
          id: id,
          kind: :file,
          name: "#{id}.md",
          mime_type: "text/markdown",
          content: "# Topic\n\nA searchable document."
        },
        %{"provider" => "fixture", "config_id" => "fixture"}
      )

    attempt = Ecto.UUID.generate()

    assert {:ok, %{root_job_id: id}} =
             ActionContract.execute(
               IndexDocument,
               %{attempt_id: attempt, record: record},
               context
             )

    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)

    children =
      Repo.all(
        from j in Oban.Job, where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(id))
      )

    {attempt, record, children}
  end

  defp chunk(job), do: Repo.get!(IngestChunkJob, job.args["chunk_job_id"])
  defp perform(job), do: IngestChunkWorker.perform(%{job | attempt: 1})
end
