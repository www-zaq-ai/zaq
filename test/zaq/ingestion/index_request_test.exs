defmodule Zaq.Ingestion.IndexRequestTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Ecto.Query

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.General.GetJobStatus
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance

  alias Zaq.Ingestion.{
    Chunk,
    Document,
    IngestChunkWorker,
    IngestJob,
    IngestJobInput,
    IngestWorker
  }

  alias Zaq.Ingestion
  alias Zaq.Ingestion.IndexRequest
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  test "rejects empty index admission without persisting jobs or inputs" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}, node_router: Zaq.NodeRouter}
    before = private_index_state()

    assert {:error, :invalid_index_document_input} =
             IndexRequest.admit(%{attempt_id: Ecto.UUID.generate(), records: []}, context)

    assert private_index_state() == before
  end

  test "rejects malformed stored record payloads" do
    assert {:error, :invalid_index_document_input} = IndexRequest.record(%{"content" => "%%%"})

    assert {:error, :invalid_index_document_input} =
             IndexRequest.record(%{"record" => %{}, "content" => "%%%"})

    assert {:error, :invalid_index_document_input} =
             IndexRequest.record(%{"content" => nil})
  end

  test "passes binary and row-list records through download without authority" do
    record = %Record{id: "download", kind: :file, content: "unchanged"}
    assert {:ok, ^record} = IndexRequest.download(record, %{})

    row_record = %Record{id: "rows", kind: :file, content: [%{"text" => "row"}]}
    assert {:ok, ^row_record} = IndexRequest.download(row_record, %{})
  end

  test "rejects malformed attempt IDs for a signed file" do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}, node_router: Zaq.NodeRouter}

    {:ok, record} =
      Provenance.seal(
        %Record{id: "bad-attempt", kind: :file, content: "private"},
        %{"provider" => "fixture", "config_id" => "fixture"}
      )

    before_record = private_index_state()

    assert {:error, :invalid_attempt_id} =
             IndexRequest.enqueue(%{attempt_id: "bad-uuid", record: record}, context)

    assert private_index_state() == before_record

    before_records = private_index_state()

    assert {:error, :invalid_attempt_id} =
             IndexRequest.enqueue(%{attempt_id: "bad-uuid", records: [record]}, context)

    assert private_index_state() == before_records
  end

  test "rejects legacy worker authority" do
    assert {:error, :invalid_index_document_input} =
             IndexRequest.worker_context(%IngestJob{index_input: nil})
  end

  property "restores signed record bytes and provenance" do
    check all(content <- binary(max_length: 128), max_runs: 20) do
      {:ok, signed} =
        Provenance.seal(
          %Record{id: "roundtrip", kind: :file, content: content},
          %{"provider" => "fixture", "config_id" => "fixture"}
        )

      payload = %{
        "record" => IndexRequest.input_metadata(signed),
        "content" => Base.encode64(content)
      }

      assert {:ok, restored} = IndexRequest.record(payload)
      assert restored.content == content
      assert {:ok, _claims} = Provenance.verify(restored)
    end
  end

  test "rejects changed replays and reports a pruned root as expired" do
    {context, record} = signed_index_request("replay", "original")
    attempt = Ecto.UUID.generate()
    request = %{attempt_id: attempt, record: record}
    assert {:ok, %{root_job_id: root_id}} = IndexRequest.enqueue(request, context)
    original = IndexRequest.read_input(root_id)

    changed = %{record | content: "changed"}

    assert {:error, :invalid_index_attempt} =
             IndexRequest.enqueue(%{request | record: changed}, context)

    assert IndexRequest.read_input(root_id) == original

    assert {1, _} = Repo.delete_all(from j in Oban.Job, where: j.id == ^root_id)
    assert IndexRequest.read_input(root_id) == nil
    assert Repo.get!(IngestJob, attempt).root_job_id == root_id

    assert {:error, :job_expired} = IndexRequest.enqueue(request, context)
    refute Repo.exists?(from j in Oban.Job, where: j.id == ^root_id)
  end

  test "rejects oversized materialized text before reserving or enqueuing it" do
    {context, record} = signed_index_request("oversized", :binary.copy("a", 20 * 1024 * 1024 + 1))
    before = private_index_state()

    assert {:error, :document_too_large} =
             IndexRequest.enqueue(%{attempt_id: Ecto.UUID.generate(), record: record}, context)

    assert private_index_state() == before
  end

  test "batch payload is private and missing private input cannot be replaced or replayed" do
    {context, record} = signed_index_request("batch", "batch bytes")
    attempt = Ecto.UUID.generate()

    assert {:ok, %{root_job_id: root_id}} =
             IndexRequest.enqueue(%{attempt_id: attempt, records: [record]}, context)

    payload = IndexRequest.read_input(root_id)

    assert payload["records"] |> hd() |> IndexRequest.record() ==
             {:ok, %{record | content: "batch bytes"}}

    assert :ok = IndexRequest.release_input(root_id)
    assert {:error, :index_input_missing} = IndexRequest.replace_input(root_id, payload)

    assert {:error, :invalid_index_attempt} =
             IndexRequest.enqueue(%{attempt_id: attempt, records: [record]}, context)

    assert Repo.get!(Oban.Job, root_id)
    assert IndexRequest.read_input(root_id) == nil
  end

  test "rejects batch payloads exceeding the aggregate byte limit without a root" do
    {context, first} = signed_index_request("large-a", "small")

    {:ok, second} =
      Provenance.seal(
        %Record{id: "large-b", kind: :file, content: :binary.copy("b", 14 * 1024 * 1024 + 1)},
        %{"provider" => "fixture", "config_id" => "fixture"}
      )

    first = %{first | content: :binary.copy("a", 14 * 1024 * 1024)}
    before = private_index_state()

    assert {:error, :invalid_index_document_input} =
             IndexRequest.enqueue(
               %{attempt_id: Ecto.UUID.generate(), records: [first, second]},
               context
             )

    assert private_index_state() == before
  end

  test "rolls back batch publication when a signed file is outside the active watch" do
    folder_source = "data_source/google_drive/watch-config/folder"
    assert {:ok, _} = Ingestion.mark_watch_active(%{source: folder_source, kind: :folder}, %{})
    context = %{watch_delivery: true}
    watched = signed_watch_record("watched", ["folder"])
    outside = signed_watch_record("outside", ["elsewhere"])

    assert {:ok, %{root_job_id: root_id}} =
             IndexRequest.enqueue(
               %{attempt_id: Ecto.UUID.generate(), records: [watched]},
               context
             )

    batch = IndexRequest.read_input(root_id)
    before_payload = batch

    files = %{
      "data_source/google_drive/watch-config/watched" => watched,
      "data_source/google_drive/watch-config/outside" => outside
    }

    assert {:error, :watch_no_longer_active} =
             IndexRequest.publish_batch(root_id, files, batch, context)

    assert IndexRequest.read_input(root_id) == before_payload

    assert Repo.all(
             from j in Oban.Job,
               where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(root_id))
           ) == []

    assert Repo.get!(Oban.Job, root_id).meta["children_sealed"] != true
  end

  test "publishes an authorized batch idempotently" do
    folder_source = "data_source/google_drive/watch-config/folder"
    assert {:ok, _} = Ingestion.mark_watch_active(%{source: folder_source, kind: :folder}, %{})
    context = %{watch_delivery: true}
    record = signed_watch_record("idempotent", ["folder"])

    assert {:ok, %{root_job_id: root_id}} =
             IndexRequest.enqueue(%{attempt_id: Ecto.UUID.generate(), records: [record]}, context)

    batch = IndexRequest.read_input(root_id)
    files = %{"data_source/google_drive/watch-config/idempotent" => record}

    assert :ok = IndexRequest.publish_batch(root_id, files, batch, context)

    children =
      Repo.all(
        from j in Oban.Job,
          where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(root_id)),
          select: j.id
      )

    refute children == []
    payload = IndexRequest.read_input(root_id)
    assert :ok = IndexRequest.publish_batch(root_id, files, batch, context)

    assert Repo.all(
             from j in Oban.Job,
               where: fragment("?->>'parent_job_id' = ?", j.meta, ^to_string(root_id)),
               select: j.id
           ) == children

    assert IndexRequest.read_input(root_id) == payload
  end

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
        %{"provider" => "fixture", "config_id" => "fixture"}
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

  defp signed_index_request(id, content) do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}, node_router: Zaq.NodeRouter}

    {:ok, record} =
      Provenance.seal(
        %Record{id: id, kind: :file, content: content, name: "#{id}.md"},
        %{"provider" => "fixture", "config_id" => "fixture"}
      )

    {context, record}
  end

  defp signed_watch_record(id, parents) do
    {:ok, record} =
      Provenance.seal(
        %Record{
          id: id,
          kind: :file,
          name: "#{id}.md",
          parent_id: List.first(parents),
          parent_ids: parents,
          attributes: %{"provider" => "google_drive", "config_id" => "watch-config"}
        },
        %{"provider" => "google_drive", "config_id" => "watch-config"}
      )

    record
  end

  defp private_index_state do
    jobs = Repo.all(from job in Oban.Job, select: job.id) |> MapSet.new()
    inputs = Repo.all(from input in IngestJobInput, select: input.root_job_id) |> MapSet.new()
    {jobs, inputs}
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
        %{"provider" => "fixture", "config_id" => "fixture"}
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
