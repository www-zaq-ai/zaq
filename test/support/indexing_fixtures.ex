defmodule Zaq.TestSupport.IndexingFixtures do
  @moduledoc false

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Ingestion.IndexDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{Document, IngestJob}
  alias Zaq.Repo

  def queue_download!(name, content, mime_type \\ "text/markdown") do
    queue_download!(%Record{
      id: name,
      name: name,
      kind: :file,
      mime_type: mime_type,
      content: content
    })
  end

  def queue_download!(%Record{} = download) do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    attempt = Ecto.UUID.generate()

    {:ok, record} =
      Provenance.seal(
        download,
        %{"provider" => "fixture", "config_id" => "fixtures"}
      )

    {:ok, _} =
      ActionContract.execute(IndexDocument, %{attempt_id: attempt, record: record}, %{
        actor: %{user_id: user.id}
      })

    Repo.get!(IngestJob, attempt)
  end

  def index_markdown_fixture!(path) do
    job = queue_download!(Path.basename(path), File.read!(path))
    complete!(job)
  end

  def complete!(job) do
    %{success: 1, failure: 0} = Oban.drain_queue(queue: :ingestion)
    %{failure: 0, discard: 0} = drain_chunks()
    job = Repo.get!(IngestJob, job.id)
    {:ok, Repo.get!(Document, job.document_id), job}
  end

  def drain_chunks(opts \\ []) do
    result = Oban.drain_queue(Keyword.put(opts, :queue, :ingestion_chunks))
    drain_reconciliation()
    result
  end

  def drain_reconciliation do
    %{failure: 0, discard: 0} =
      Oban.drain_queue(queue: :ingestion_reconciliation, with_scheduled: true)
  end
end
