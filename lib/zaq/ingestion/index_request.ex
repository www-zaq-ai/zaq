defmodule Zaq.Ingestion.IndexRequest do
  @moduledoc "Admits an authorized indexing request and persists its input for the ingestion worker."

  import Ecto.Query

  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.{DocumentSelection, Record}
  alias Zaq.Contracts.Record.Provenance

  alias Zaq.Ingestion.{
    ChunkRefresh,
    ChunkRefreshSource,
    DocumentConversion,
    ExternalSource,
    IngestBatchWorker,
    IngestJob,
    IngestJobInput,
    IngestWorker,
    ProcessingActions,
    RecordSource,
    SourceBinding
  }

  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @max_batch_content_bytes 28 * 1024 * 1024
  @max_batch_files 1_000

  @doc "Validates cross-role admission and enqueues the selected signed Records."
  def admit(request, context) do
    case Zoi.parse(DocumentSelection.index_schema(), request) do
      {:ok, params} -> enqueue(params, context)
      {:error, _errors} -> {:error, :invalid_index_document_input}
    end
  end

  @doc "Reserves the signed source and returns a stable Oban root ID for the attempt."
  def enqueue(%{attempt_id: attempt, record: %Record{kind: :file} = record} = params, context)
      when not is_map_key(params, :records) do
    record = queued_record(record, context)

    with {:ok, id} <- Ecto.UUID.cast(attempt),
         {:ok, source} <- validate_record(record),
         context = refresh_context(context, record),
         {:ok, owner} <- ChunkRefreshSource.owner(context, source) do
      fingerprint = fingerprint(record, params[:image_handling])

      Repo.transaction(fn ->
        admit_and_enqueue(
          id,
          record,
          source,
          params[:image_handling],
          owner.id,
          fingerprint,
          context
        )
      end)
    else
      :error -> {:error, :invalid_attempt_id}
      {:error, _reason} = error -> error
    end
  end

  def enqueue(%{attempt_id: id, record: %Record{kind: :folder} = record} = params, context)
      when not is_map_key(params, :records) do
    enqueue_batch(id, [record], params[:image_handling], context)
  end

  def enqueue(%{attempt_id: id, records: [_ | _] = records} = params, context)
      when not is_map_key(params, :record) do
    enqueue_batch(id, records, params[:image_handling], context)
  end

  def enqueue(_params, _context), do: {:error, :invalid_index_document_input}

  defp admit_and_enqueue(id, record, source, mode, owner_id, fingerprint, context) do
    with {:ok, job} <- admit_request(id, record, source, owner_id, fingerprint, context),
         {:ok, root} <- enqueue_job(job, owner_id),
         :ok <- retain_input(job, root.id, record_payload(record, mode)) do
      %{root_job_id: root.id}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Validates an indexing input and returns its verified Channels source."
  def validate_record(%Record{kind: kind, content: content} = record)
      when kind in [:file, :folder] and
             (is_nil(content) or (kind == :file and is_binary(content) and byte_size(content) > 0)) do
    with :ok <- RecordSource.check_input_size(record),
         do: ChunkRefreshSource.source_key(record, kind)
  end

  def validate_record(_record), do: {:error, :invalid_index_document_input}

  @doc "Loads the current actor or watch context for a queued file."
  def worker_context(job) do
    with {:ok, context} <- worker_authority(job) do
      {:ok, Map.put(context, :ingestion_input, true)}
    end
  end

  defp worker_authority(%IngestJob{index_input: %{"watch" => true}, source_record: source}) do
    with {:ok, record} <- Record.from_map(source),
         {:ok, _owner} <- ChunkRefreshSource.owner(%{watch_record: record}) do
      {:ok, %{watch_record: record, watch_delivery: true, skip_permissions: true}}
    end
  end

  defp worker_authority(%IngestJob{index_input: %{"owner_id" => _} = input}),
    do: batch_context(input)

  defp worker_authority(_job), do: {:error, :invalid_index_document_input}

  @doc "Reloads a lazy file through Channels using the current worker authority."
  def fetch_lazy(source, context) do
    with {:ok, record} <- fetch_index_source(source, context),
         context = refresh_context(context, record),
         {:ok, _owner} <- ChunkRefreshSource.owner(context, source) do
      {:ok, record, context}
    end
  end

  defp fetch_index_source(source, context) do
    if SourceBinding.supported?(source) do
      with {:ok, _binding, record} <- SourceBinding.refresh(source, context), do: {:ok, record}
    else
      RecordSource.fetch_source(source, context)
    end
  end

  @doc "Rechecks the owner of queued bytes before using them as source-backed input."
  def authorize_materialized(%Record{} = record, source, context) do
    case {ChunkRefreshSource.source_key(record), SourceBinding.supported?(source)} do
      {{:ok, ^source}, true} ->
        with {:ok, _fresh, fresh_context} <- fetch_lazy(source, context),
             do: {:ok, record, fresh_context}

      {{:ok, ^source}, false} ->
        {:ok, record, context}

      {{:ok, _different}, _} ->
        {:error, :source_identity_changed}

      {{:error, _reason} = error, _} ->
        error
    end
  end

  @doc "Downloads an authorized lazy Channels record through the existing Action."
  def download(%Record{content: content} = record, _context)
      when is_binary(content) or is_list(content),
      do: {:ok, record}

  def download(%Record{} = record, context) do
    with {:ok, record} <- download_record(record),
         {:ok, %{record: downloaded}} <-
           ProcessingActions.execute(
             DownloadDocument,
             %{record: record},
             RecordSource.channels_context(context)
           ) do
      {:ok, downloaded}
    end
  end

  defp download_record(%Record{materialization_handle: handle} = record) when is_binary(handle),
    do: {:ok, record}

  defp download_record(record) do
    with {:ok, claims} <- Provenance.verify(record),
         {:ok, source} <- ChunkRefreshSource.source_key(record),
         {:ok, %{provider: provider, config_id: config_id, file_id: file_id}} <-
           ExternalSource.parse_source(source),
         {:ok, handle} <-
           DataSourceDocument.issue(provider, file_id, %{
             "config_id" => config_id,
             "document_mime_type" => record.mime_type
           }) do
      bind_download_handle(%{record | materialization_handle: handle}, claims)
    end
  end

  defp bind_download_handle(record, %{"source" => _} = claims),
    do: Provenance.seal(record, claims)

  defp bind_download_handle(record, _legacy_claims), do: {:ok, record}

  @doc "Rehydrates the materialized input on the worker, where the stored bytes are private."
  def record(%{"record" => record, "content" => nil}), do: Record.from_map(record)

  def record(%{"record" => record, "content" => content}) do
    case Base.decode64(content) do
      {:ok, bytes} -> Record.from_map(Map.put(record, "content", bytes))
      :error -> {:error, :invalid_index_document_input}
    end
  end

  def record(_input), do: {:error, :invalid_index_document_input}

  @doc "Reads the private input for a tracked ingestion job."
  def read_input(root_job_id) do
    case Repo.get(IngestJobInput, root_job_id) do
      %IngestJobInput{payload: payload} -> payload
      nil -> nil
    end
  end

  @doc "Replaces private input after file preparation or batch expansion."
  def replace_input(root_job_id, payload) do
    with %IngestJobInput{} = input <- Repo.get(IngestJobInput, root_job_id),
         {:ok, _input} <- input |> Ecto.Changeset.change(payload: payload) |> Repo.update() do
      :ok
    else
      nil -> {:error, :index_input_missing}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Releases the private input once the index has started."
  def release_input(root_job_id) do
    from(i in IngestJobInput, where: i.root_job_id == ^root_job_id) |> Repo.delete_all()
    :ok
  end

  defp admit_request(id, record, source, owner_id, fingerprint, context) do
    case Repo.get(IngestJob, id) do
      nil ->
        with :ok <- reserve_admission(id, record, context) do
          persist_request(id, record, source, owner_id, fingerprint, context)
        end

      job ->
        match_request(job, owner_id, fingerprint)
    end
  end

  defp reserve_admission(id, record, %{back_office: true} = context) do
    with {:ok, user} <- ChunkRefreshSource.owner(context) do
      if user.role.name == "super_admin" do
        reserve_admission(id, record, Map.delete(context, :back_office))
      else
        # A regular BO user must pass the fresh Channels read check before
        # their job can fence other writers for this source.
        :ok
      end
    end
  end

  defp reserve_admission(id, record, context) do
    with {:ok, ^id} <- ChunkRefresh.reserve(id, record, context), do: :ok
  end

  defp persist_request(id, record, source, owner_id, fingerprint, context) do
    changeset =
      IngestJob.changeset(%IngestJob{id: id}, %{
        file_path: source,
        mode: "async",
        source_record: input_metadata(record),
        index_input: stored_authority(owner_id, context, fingerprint)
      })

    with {:ok, _job} <- Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:id]) do
      match_request(Repo.get!(IngestJob, id), owner_id, fingerprint)
    end
  end

  defp record_payload(record, image_handling) do
    %{
      "record" => input_metadata(record),
      "content" => if(is_binary(record.content), do: Base.encode64(record.content)),
      "image_handling" => image_handling
    }
  end

  defp retain_input(%IngestJob{root_job_id: id}, _root, _payload) when is_integer(id),
    do: :ok

  defp retain_input(_job, root_job_id, input) do
    case Repo.insert(%IngestJobInput{root_job_id: root_job_id, payload: input}) do
      {:ok, _input} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp match_request(%IngestJob{index_input: input} = job, owner_id, fingerprint) do
    case input do
      %{"owner_id" => ^owner_id, "fingerprint" => ^fingerprint} -> {:ok, job}
      _ -> {:error, :invalid_index_attempt}
    end
  end

  @doc "Projects a Record for persistence without bytes or a transient download handle."
  def input_metadata(record) do
    ref =
      case Provenance.without_materialization_handle(record.provenance_ref) do
        {:ok, ref} -> ref
        {:error, _reason} -> nil
      end

    record
    |> Map.put(:provenance_ref, ref)
    |> Record.to_public_map()
    |> Map.drop([:content, :materialization_handle, :parent_ids, :lifecycle_state])
  end

  defp fingerprint(record, mode) do
    content_hash = if is_binary(record.content), do: :crypto.hash(:sha256, record.content)
    digest({input_metadata(record), content_hash, mode})
  end

  defp digest(input) do
    :sha256 |> :crypto.hash(:erlang.term_to_binary(input, [:deterministic])) |> Base.encode64()
  end

  defp refresh_context(%{watch_delivery: true} = context, record),
    do: Map.put(context, :watch_record, record)

  defp refresh_context(context, _record), do: context

  defp enqueue_batch(attempt, records, mode, context) do
    records = Enum.map(records, &queued_record(&1, context))

    with {:ok, id} <- Ecto.UUID.cast(attempt),
         :ok <- validate_batch(records),
         {:ok, owner} <- selection_owner(records, context) do
      fingerprint = digest(Enum.map(records, &fingerprint(&1, mode)))

      batch =
        Map.merge(stored_authority(owner.id, context, fingerprint), %{
          "records" => Enum.map(records, &record_payload(&1, mode)),
          "image_handling" => mode
        })

      Repo.transact(fn -> persist_batch(id, batch) end)
    else
      :error -> {:error, :invalid_attempt_id}
      {:error, _reason} = error -> error
    end
  end

  defp persist_batch(id, batch) do
    with {:ok, root} <-
           JobTracking.insert_root(
             IngestBatchWorker.new(%{"attempt_id" => id}),
             batch["owner_id"],
             false
           ),
         :ok <- store_batch(root, batch) do
      {:ok, %{root_job_id: root.id}}
    end
  end

  defp validate_batch(records) do
    if length(records) <= @max_batch_files and batch_bytes(records) <= @max_batch_content_bytes and
         Enum.all?(records, &match?({:ok, _}, validate_record(&1))),
       do: :ok,
       else: {:error, :invalid_index_document_input}
  end

  defp batch_bytes(records) do
    Enum.reduce(records, 0, fn
      %Record{content: content}, bytes when is_binary(content) -> bytes + byte_size(content)
      _record, bytes -> bytes
    end)
  end

  defp selection_owner(records, %{watch_delivery: true} = context) do
    Enum.reduce_while(records, {:error, :invalid_index_document_input}, fn record, _owner ->
      case ChunkRefreshSource.owner(refresh_context(context, record)) do
        {:ok, _owner} = result -> {:cont, result}
        error -> {:halt, error}
      end
    end)
  end

  defp selection_owner(_records, context), do: ChunkRefreshSource.owner(context)

  defp store_batch(%Oban.Job{id: root_id, conflict?: true}, batch) do
    expected = Map.drop(batch, ["records", "image_handling"])

    case read_input(root_id) do
      %{} = input ->
        if Map.take(input, Map.keys(expected)) == expected,
          do: :ok,
          else: {:error, :invalid_index_attempt}

      nil ->
        {:error, :invalid_index_attempt}
    end
  end

  defp store_batch(root, batch), do: retain_input(%IngestJob{}, root.id, batch)

  @doc "Revalidates the actor for a previously admitted batch."
  def batch_context(%{"watch" => true}),
    do: {:ok, %{watch_delivery: true, skip_permissions: true}}

  def batch_context(%{"back_office" => true, "owner_id" => user_id}) do
    actor = %{user_id: user_id}
    context = %{actor: actor, back_office: true}

    with {:ok, user} <- ChunkRefreshSource.owner(context),
         do: {:ok, Map.put(context, :skip_permissions, user.role.name == "super_admin")}
  end

  def batch_context(%{"owner_id" => user_id}) do
    actor = %{user_id: user_id}

    with {:ok, _user} <- ChunkRefreshSource.authorize(actor) do
      {:ok, %{actor: actor, skip_permissions: true}}
    end
  end

  @doc "Atomically publishes file jobs under a batch root and releases its staged inputs."
  def publish_batch(root_id, files, batch, context) do
    Repo.transact(fn ->
      Repo.one!(from job in Oban.Job, where: job.id == ^root_id, lock: "FOR UPDATE")

      if JobTracking.sealed?(root_id) do
        {:ok, :ok}
      else
        publish_file_jobs(root_id, files, batch, context)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp publish_file_jobs(root_id, files, batch, context) do
    children =
      files
      |> Enum.sort_by(fn {source, _record} -> source end)
      |> Enum.map(fn {source, record} -> admit_child(source, record, batch, context) end)

    with :ok <- JobTracking.expand(root_id, children, %{"file_count" => map_size(files)}),
         :ok <- replace_input(root_id, Map.drop(batch, ["records"])) do
      {:ok, :ok}
    end
  end

  defp admit_child(source, record, batch, context) do
    id = Ecto.UUID.generate()
    context = refresh_context(context, record)
    record = queued_record(record, context)
    mode = batch["image_handling"]
    fingerprint = fingerprint(record, mode)

    case admit_request(id, record, source, batch["owner_id"], fingerprint, context) do
      {:ok, job} -> tracked_child(job, record_payload(record, mode))
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp tracked_child(job, payload) do
    changeset =
      IngestWorker.new(IngestWorker.args(job.id),
        meta: %{"children_sealed" => false, "retention_hold" => true}
      )

    {"index_file", changeset,
     fn child ->
       with {:ok, _job} <- link_job(job, child.id), do: retain_input(job, child.id, payload)
     end}
  end

  defp queued_record(%Record{} = record, %{back_office: true}), do: %{record | content: nil}
  defp queued_record(record, _context), do: DocumentConversion.normalize_rows(record)

  defp stored_authority(owner_id, context, fingerprint) do
    %{
      "owner_id" => owner_id,
      "fingerprint" => fingerprint,
      "watch" => context[:watch_delivery] == true,
      "back_office" => context[:back_office] == true
    }
  end

  defp enqueue_job(%IngestJob{root_job_id: id}, _owner_id) when is_integer(id) do
    case Repo.get(Oban.Job, id) do
      %Oban.Job{} = root -> {:ok, root}
      nil -> {:error, :job_expired}
    end
  end

  defp enqueue_job(job, owner_id) do
    with {:ok, root} <-
           JobTracking.insert_root(
             IngestWorker.new(IngestWorker.args(job.id), meta: %{"retention_hold" => true}),
             owner_id,
             false
           ),
         {:ok, _job} <- link_job(job, root.id) do
      {:ok, root}
    end
  end

  defp link_job(job, id), do: job |> Ecto.Changeset.change(root_job_id: id) |> Repo.update()
end
