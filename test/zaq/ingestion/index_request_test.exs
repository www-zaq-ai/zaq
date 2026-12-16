defmodule Zaq.Ingestion.IndexRequestTest do
  use Zaq.DataCase, async: false

  import Ecto.Query

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.General.GetJobStatus
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{Chunk, Document, IngestChunkWorker, IngestJob, IngestWorker}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  test "enqueues once and indexes through the workers without putting input in Oban" do
    SystemConfigFixtures.seed_embedding_config(%{model: "index-model", dimension: 1536})
    :ok = Chunk.create_table(1536)

    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}, node_router: Zaq.NodeRouter}
    attempt = Ecto.UUID.generate()
    content = "# Searchable\n\nThis input stays private."

    {:ok, record} =
      Provenance.seal(
        %Record{
          id: "file",
          kind: :file,
          content: content,
          name: "source.md",
          mime_type: "text/markdown"
        },
        %{"provider" => "disk", "config_id" => "fixture"}
      )

    params = %{attempt_id: attempt, record: record}
    assert {:ok, %{root_job_id: id}} = ActionContract.execute(IndexDocument, params, context)
    assert {:ok, %{root_job_id: ^id}} = ActionContract.execute(IndexDocument, params, context)
    refute Repo.exists?(Document)

    root = Repo.get!(Oban.Job, id)
    refute inspect(root.args) =~ content
    assert root.args == IngestWorker.args(attempt)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(1536, 0.125))
    end)

    assert :ok = IngestWorker.perform(%{root | attempt: 1})
    assert :ok = IngestWorker.perform(Repo.get!(Oban.Job, id))

    [child] =
      Repo.all(
        from j in Oban.Job, where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(id))
      )

    assert {:ok, %{terminal: false, total: 2}} =
             ActionContract.execute(GetJobStatus, %{root_job_id: id}, context)

    assert :ok = IngestChunkWorker.perform(%{child | attempt: 1})
    assert :ok = IngestChunkWorker.perform(%{child | attempt: 2})
    assert %{status: "processing"} = Repo.get!(IngestJob, attempt)
    assert %{success: 1} = Oban.drain_queue(queue: :ingestion)
    assert %{success: 1} = IndexingFixtures.drain_chunks()

    assert %{status: "completed", document_id: document_id, index_input: %{"owner_id" => _}} =
             Repo.get!(IngestJob, attempt)

    assert Repo.get!(Document, document_id).content == content
    assert Chunk.count_by_document(document_id) == 1

    next = %{
      params
      | attempt_id: Ecto.UUID.generate(),
        record: %{record | content: "# New\n\nReplacement input."}
    }

    assert {:ok, %{root_job_id: next_id}} = ActionContract.execute(IndexDocument, next, context)
    next_root = Repo.get!(Oban.Job, next_id)
    assert :ok = IngestWorker.perform(%{next_root | attempt: 1})

    [next_child] =
      Repo.all(
        from j in Oban.Job,
          where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(next_id))
      )

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn |> Plug.Conn.put_resp_header("retry-after", "5") |> Plug.Conn.send_resp(429, "")
    end)

    assert {:snooze, 5} = IngestChunkWorker.perform(%{next_child | attempt: 1})
    assert Repo.get!(Document, document_id).content == content
    assert Chunk.count_by_document(document_id) == 1
  end

  test "rejects jobs with obsolete arguments and instructs the caller to enqueue again" do
    job = Repo.insert!(IngestJob.changeset(%IngestJob{}, %{file_path: "old.md", mode: "async"}))

    assert {:cancel, :unsupported_job_version} =
             IngestWorker.perform(%Oban.Job{args: %{"job_id" => job.id}})

    assert Repo.get!(IngestJob, job.id).status == "failed"
    assert {:error, :enqueue_again} = Zaq.Ingestion.retry_job(job.id)
  end

  @tag timeout: 180_000
  test "queues more than 256 chunks without starting embedding in the enqueue call" do
    SystemConfigFixtures.seed_embedding_config(%{model: "index-model", dimension: 1536})
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}, node_router: Zaq.NodeRouter}

    content = Enum.map_join(1..300, "\n\n", fn i -> "# Section #{i}\n\nSearchable text #{i}." end)

    {:ok, record} =
      Provenance.seal(
        %Record{
          id: "large",
          kind: :file,
          content: content,
          name: "large.md",
          mime_type: "text/markdown"
        },
        %{"provider" => "disk", "config_id" => "fixture"}
      )

    params = %{attempt_id: Ecto.UUID.generate(), record: record}
    assert {:ok, %{root_job_id: id}} = ActionContract.execute(IndexDocument, params, context)
    assert {:ok, %{total: 1}} = ActionContract.execute(GetJobStatus, %{root_job_id: id}, context)

    assert :ok = IngestWorker.perform(%{Repo.get!(Oban.Job, id) | attempt: 1})

    assert {:ok, %{terminal: false, total: total, details: [_], next_offset: 1}} =
             ActionContract.execute(GetJobStatus, %{root_job_id: id, limit: 1}, context)

    assert total > 256
    refute Repo.exists?(Document)
  end
end
