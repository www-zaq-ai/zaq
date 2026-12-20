defmodule Zaq.Ingestion.IngestWorkerCoverageTest do
  use Zaq.DataCase, async: false

  import Ecto.Query

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{IngestChunkJob, IngestJob, IngestJobInput, IngestWorker}
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo
  alias Zaq.TestSupport.IndexingFixtures

  defmodule ChannelsStub do
    alias Zaq.Channels.Materializers.DataSourceDocument

    def get_file(provider, %{"file_id" => id, "config_id" => config}, context) do
      case Process.get(:ingest_worker_get_file_callback) do
        callback when is_function(callback, 3) ->
          callback.(provider, %{"file_id" => id, "config_id" => config}, context)

        _ ->
          {:ok, %{record: signed_file(id, provider, config)}}
      end
    end

    def download_document(provider, %{"file_id" => id, "config_id" => config}, _context) do
      record = signed_file(id, provider, config)
      {:ok, %{record: %{record | content: "# Watched\n\nSearchable content."}}}
    end

    def list_files(_provider, _params, _context),
      do: {:ok, %{resource_type: :file, records: [], pagination: %{has_more?: false}}}

    def signed_file(id, provider, config) do
      {:ok, handle} = DataSourceDocument.issue(provider, id, %{"config_id" => config})

      {:ok, record} =
        Provenance.seal(
          %Record{
            id: id,
            kind: :file,
            name: "watched.md",
            mime_type: "text/markdown",
            parent_id: "folder",
            parent_ids: ["folder"],
            materialization_handle: handle,
            attributes: %{"provider" => provider, "config_id" => config}
          },
          %{"provider" => provider, "config_id" => config}
        )

      record
    end
  end

  setup do
    previous = Application.fetch_env(:zaq, :ingestion_data_source_bridge_module)

    Application.put_env(:zaq, :ingestion_data_source_bridge_module, ChannelsStub)

    on_exit(fn ->
      case previous do
        {:ok, value} ->
          Application.put_env(:zaq, :ingestion_data_source_bridge_module, value)

        :error ->
          Application.delete_env(:zaq, :ingestion_data_source_bridge_module)
      end
    end)

    :ok
  end

  test "rejects missing and mismatched run IDs without changing rows or private input" do
    first = IndexingFixtures.queue_download!("first.md", "# First\n\nSearchable first.")
    second = IndexingFixtures.queue_download!("second.md", "# Second\n\nSearchable second.")
    first_input = Repo.get!(IngestJobInput, first.root_job_id)
    second_input = Repo.get!(IngestJobInput, second.root_job_id)
    first_root = Repo.get!(Oban.Job, first.root_job_id)

    assert {:cancel, :job_not_found} =
             IngestWorker.perform(%{
               first_root
               | args: IngestWorker.args(Ecto.UUID.generate())
             })

    assert {:cancel, :job_not_found} =
             IngestWorker.perform(%{
               first_root
               | args: IngestWorker.args(second.id)
             })

    assert Repo.get!(IngestJob, first.id) == first
    assert Repo.get!(IngestJob, second.id) == second
    assert Repo.get!(IngestJobInput, first.root_job_id) == first_input
    assert Repo.get!(IngestJobInput, second.root_job_id) == second_input
  end

  test "rejects bounded JSON-compatible arguments without a job ID" do
    job = IndexingFixtures.queue_download!("args.md", "# Args\n\nSearchable content.")
    root = Repo.get!(Oban.Job, job.root_job_id)
    version = IngestWorker.args(job.id)["version"]

    for args <- [
          %{},
          %{"version" => version},
          %{"version" => version, "extra" => "value"},
          %{"version" => version + 1},
          %{"version" => nil, "extra" => 1}
        ] do
      assert {:cancel, :unsupported_job_version} =
               IngestWorker.perform(%{root | args: args})
    end
  end

  test "resumes processing and publishes staged Markdown and linked chunk workers" do
    job = IndexingFixtures.queue_download!("resume.md", "# Resume\n\nOne searchable chunk.")
    started_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    Repo.update!(Ecto.Changeset.change(job, status: "processing", started_at: started_at))

    assert :ok = perform_root(job)

    assert %IngestJob{status: "processing", started_at: ^started_at} =
             Repo.get!(IngestJob, job.id)

    assert %{"markdown" => "# Resume\n\nOne searchable chunk."} =
             Repo.get!(IngestJobInput, job.root_job_id).payload

    assert [%IngestChunkJob{oban_job_id: oban_id, chunk_index: 1}] =
             Repo.all(from c in IngestChunkJob, where: c.ingest_job_id == ^job.id)

    assert is_integer(oban_id)
  end

  test "does not prepare a run already marked terminal" do
    job = IndexingFixtures.queue_download!("terminal.md", "# Terminal\n\nSearchable content.")
    input = Repo.get!(IngestJobInput, job.root_job_id)

    Repo.update!(Ecto.Changeset.change(job, status: "cancelled", error: "sentinel"))

    assert {:cancel, :job_terminal} = perform_root(job)
    assert %IngestJob{status: "cancelled", error: "sentinel"} = Repo.get!(IngestJob, job.id)
    assert Repo.get!(IngestJobInput, job.root_job_id) == input
    refute chunk_jobs?(job)
  end

  test "fails nonempty Markdown with no searchable content and credential guidance" do
    job = IndexingFixtures.queue_download!("blank.md", " \n\t  ")

    assert {:cancel, :no_searchable_content} = perform_root(job, 1)

    assert %IngestJob{
             status: "failed",
             completed_at: %DateTime{},
             error: error
           } = Repo.get!(IngestJob, job.id)

    assert error =~ "image-to-text provider credentials"
    refute chunk_jobs?(job)
  end

  test "reports a missing private input if it disappears during lazy preparation" do
    job = lazy_job()

    Process.put(:ingest_worker_get_file_callback, fn provider, params, _context ->
      Repo.delete!(Repo.get!(IngestJobInput, job.root_job_id))
      {:ok, %{record: ChannelsStub.signed_file(params["file_id"], provider, params["config_id"])}}
    end)

    assert {:error, :index_input_missing} = perform_root(job, 1)

    assert %IngestJob{status: "pending", error: "Attempt 1 failed: index_input_missing"} =
             Repo.get!(IngestJob, job.id)

    refute chunk_jobs?(job)
    refute sealed?(job)
  end

  test "keeps a run and input unchanged if it becomes terminal during preparation" do
    job = lazy_job()
    input = Repo.get!(IngestJobInput, job.root_job_id)

    Process.put(:ingest_worker_get_file_callback, fn provider, params, _context ->
      current = Repo.get!(IngestJob, job.id)
      Repo.update!(Ecto.Changeset.change(current, status: "cancelled", error: "sentinel"))

      {:ok, %{record: ChannelsStub.signed_file(params["file_id"], provider, params["config_id"])}}
    end)

    assert {:cancel, :job_terminal} = perform_root(job, 1)
    assert %IngestJob{status: "cancelled", error: "sentinel"} = Repo.get!(IngestJob, job.id)
    assert Repo.get!(IngestJobInput, job.root_job_id) == input
    refute chunk_jobs?(job)
    refute sealed?(job)
  end

  test "ignores a preparation failure after the run becomes terminal" do
    job = lazy_job()
    input = Repo.get!(IngestJobInput, job.root_job_id)

    Process.put(:ingest_worker_get_file_callback, fn _provider, _params, _context ->
      current = Repo.get!(IngestJob, job.id)
      Repo.update!(Ecto.Changeset.change(current, status: "cancelled", error: "sentinel"))
      {:error, :not_found}
    end)

    assert {:cancel, :job_terminal} = perform_root(job, 1)
    assert %IngestJob{status: "cancelled", error: "sentinel"} = Repo.get!(IngestJob, job.id)
    assert Repo.get!(IngestJobInput, job.root_job_id) == input
    refute chunk_jobs?(job)
  end

  test "formats binary and tuple preparation errors on the first attempt" do
    for {reason, error} <- [
          {"provider unavailable", "Attempt 1 failed: provider unavailable"},
          {{:provider, :unavailable}, "Attempt 1 failed: Document preparation failed"}
        ] do
      job = lazy_job()

      Process.put(:ingest_worker_get_file_callback, fn _provider, _params, _context ->
        {:error, reason}
      end)

      assert {:error, ^reason} = perform_root(job, 1)
      assert %IngestJob{status: "pending", error: ^error} = Repo.get!(IngestJob, job.id)
    end
  end

  test "returns changeset errors when a preparation failure cannot be saved" do
    job = lazy_job()

    Repo.update_all(
      from(run in IngestJob, where: run.id == ^job.id),
      set: [status: "processing", mode: ""]
    )

    Process.put(:ingest_worker_get_file_callback, fn _provider, _params, _context ->
      {:error, :not_found}
    end)

    assert {:error, %Ecto.Changeset{} = changeset} = perform_root(job, 1)
    assert "can't be blank" in errors_on(changeset).mode
    assert %IngestJob{status: "processing", mode: ""} = Repo.get!(IngestJob, job.id)
  end

  defp lazy_job do
    provider = "fixture_drive"
    config_id = "worker-coverage"
    file_id = Ecto.UUID.generate()
    source = "data_source/#{provider}/#{config_id}/"
    record = ChannelsStub.signed_file(file_id, provider, config_id)

    assert {:ok, _document} =
             Zaq.Ingestion.mark_watch_active(
               %{source: source <> "folder", kind: :folder},
               %{}
             )

    assert {:ok, %{root_job_id: root_id}} =
             Zaq.Ingestion.process_data_source_changes(%{
               provider: provider,
               config_id: config_id,
               records: [record]
             })

    Repo.get_by!(IngestJob, root_job_id: root_id)
  end

  defp perform_root(job, attempt \\ 1) do
    root = Repo.get!(Oban.Job, job.root_job_id)
    IngestWorker.perform(%{root | attempt: attempt, state: "executing"})
  end

  defp chunk_jobs?(job) do
    Repo.exists?(from c in IngestChunkJob, where: c.ingest_job_id == ^job.id)
  end

  defp sealed?(job), do: JobTracking.sealed?(job.root_job_id)
end
