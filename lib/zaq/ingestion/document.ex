defmodule Zaq.Ingestion.Document do
  @moduledoc """
  Ecto schema for ingested documents.

  Stores the original uploaded document content and metadata.
  Each document has many associated chunks (see `Zaq.Ingestion.Chunk`).

  `watch_status`, `watch_requested_at`, `watch_updated_at`, and `watch_error`
  are user-facing watch state for BO. Provider runtime state such as channel ids
  and checkpoints is intentionally stored in `Zaq.Engine.DataSources.WatchChannel`,
  not on documents. External provider documents may carry provider parent ids in
  metadata so provider delete/tombstone signals can remove moved or deleted
  watched descendants even when the signal is sparse.

  Replaces the legacy `dubai_health_files` table from zaq_agent.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Zaq.Ingestion.{
    Chunk,
    ChunkLanguages,
    ChunkRefresh,
    ExternalSource,
    SyncSourcePermissionsWorker
  }

  alias Zaq.Permissions.DocumentPermission, as: Permission
  alias Zaq.Repo

  @type t :: %__MODULE__{}

  schema "documents" do
    field :title, :string
    field :source, :string
    field :content, :string
    field :content_type, :string, default: "markdown"
    field :metadata, :map, default: %{}
    field :chunk_refresh_id, Ecto.UUID
    field :chunk_refresh_started_at, :utc_datetime_usec
    field :watch_status, :string, default: "unwatched"
    field :watch_requested_at, :utc_datetime
    field :watch_updated_at, :utc_datetime
    field :watch_error, :string

    has_many :chunks, Chunk
    has_many :permissions, Permission, foreign_key: :resource_id, references: :id

    timestamps(type: :utc_datetime)
  end

  @required_fields ~w(source)a
  @watch_statuses ~w(unwatched pending watched error)

  @optional_fields ~w(title content content_type metadata watch_status watch_requested_at watch_updated_at watch_error)a

  def changeset(document, attrs) do
    document
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:content_type, ~w(markdown text html))
    |> validate_inclusion(:watch_status, @watch_statuses)
    |> unique_constraint(:source)
    |> maybe_set_title()
  end

  @doc "Returns supported user-facing document watch statuses."
  def watch_statuses, do: @watch_statuses

  # -- Query API --

  @doc """
  Creates a new document.
  """
  def create(attrs) do
    %__MODULE__{}
    |> changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Stores content and metadata for the requested source generation.
  With `reset_chunks?: true`, the initial chunk deletion commits with the document.
  A superseded request returns `{:error, :stale_refresh}`.
  """
  def upsert(attrs, requested_at \\ DateTime.utc_now(), opts \\ []) do
    changeset =
      %__MODULE__{} |> changeset(attrs) |> put_change(:chunk_refresh_started_at, requested_at)

    upsert_version(changeset, requested_at, opts[:reset_chunks?])
  end

  defp upsert_version(%{valid?: false} = changeset, _requested_at, _reset?),
    do: {:error, %{changeset | action: :insert}}

  defp upsert_version(changeset, requested_at, reset?) do
    source = get_field(changeset, :source)

    ChunkRefresh.pipeline_setup(source, requested_at, fn ->
      with {:ok, document} <- upsert_source(changeset, source, requested_at) do
        {:ok, {document, reset_chunks(document, reset?)}}
      end
    end)
    |> case do
      {:ok, {document, deleted_count}} ->
        if deleted_count > 0, do: ChunkLanguages.invalidate()
        {:ok, document}

      {:error, _reason} = error ->
        error
    end
  end

  defp upsert_source(changeset, source, requested_at) do
    if match?({:ok, _coordinates}, ExternalSource.coordinates(source)) do
      case insert_if_missing(changeset) do
        {:inserted, document} -> schedule_initial_permissions!(document)
        :exists -> replace_content(changeset, requested_at)
        {:error, _reason} = error -> error
      end
    else
      replace_content(changeset, requested_at)
    end
  end

  defp reset_chunks(document, true) do
    {deleted_count, _} = Chunk.delete_by_document(document.id, invalidate?: false)
    deleted_count
  end

  defp reset_chunks(_document, _reset?), do: 0

  defp schedule_initial_permissions!(document) do
    case schedule_permissions(document) do
      {:ok, _document} = result -> result
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp replace_content(changeset, requested_at) do
    replace =
      from(document in __MODULE__,
        where:
          is_nil(document.chunk_refresh_started_at) or
            document.chunk_refresh_started_at < ^requested_at or
            (document.chunk_refresh_started_at == ^requested_at and
               is_nil(document.chunk_refresh_id)),
        update: [
          set: [
            content: fragment("EXCLUDED.content"),
            title: fragment("EXCLUDED.title"),
            content_type: fragment("EXCLUDED.content_type"),
            metadata: fragment("EXCLUDED.metadata"),
            chunk_refresh_id: nil,
            chunk_refresh_started_at: ^requested_at,
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]
      )

    changeset
    |> Repo.insert(
      on_conflict: replace,
      conflict_target: :source,
      returning: true,
      stale_error_field: :chunk_refresh_started_at
    )
    |> case do
      {:error, %Ecto.Changeset{errors: [chunk_refresh_started_at: {_message, [stale: true]}]}} ->
        {:error, :stale_refresh}

      result ->
        result
    end
  end

  @doc """
  Inserts a document only if no record with the same source exists.
  Used by upload tracking to make a file visible in the browser without
  overwriting content from a prior ingestion run.

  Use `sync_permissions?: true` inside the indexing transaction to enqueue
  initial permission sync only if a new source-backed document is inserted.
  """
  def insert_new(attrs, opts \\ []) do
    changeset = changeset(%__MODULE__{}, attrs)

    case insert_if_missing(changeset) do
      :exists ->
        case Repo.get_by(__MODULE__, source: get_field(changeset, :source)) do
          nil -> {:error, :stale_refresh}
          doc -> {:ok, doc}
        end

      {:inserted, doc} ->
        if Keyword.get(opts, :sync_permissions?, false),
          do: schedule_permissions(doc),
          else: {:ok, doc}

      {:error, _reason} = error ->
        error
    end
  end

  defp insert_if_missing(changeset) do
    changeset
    |> Repo.insert(on_conflict: :nothing, conflict_target: :source, returning: true)
    |> case do
      {:ok, %__MODULE__{id: nil}} -> :exists
      {:ok, %__MODULE__{} = doc} -> {:inserted, doc}
      {:error, _reason} = error -> error
    end
  end

  defp schedule_permissions(doc) do
    with :ok <- SyncSourcePermissionsWorker.enqueue(doc.source), do: {:ok, doc}
  end

  @doc """
  Returns a document by ID.
  """
  def get(id), do: Repo.get(__MODULE__, id)

  @doc """
  Returns a document by ID, raises if not found.
  """
  def get!(id), do: Repo.get!(__MODULE__, id)

  @doc """
  Returns a document by source.
  """
  def get_by_source(source) do
    Repo.get_by(__MODULE__, source: source)
  end

  @doc """
  Returns documents for the given sources.
  """
  def list_by_sources(sources) when is_list(sources) do
    sources = Enum.uniq(sources)

    from(d in __MODULE__, where: d.source in ^sources)
    |> Repo.all()
  end

  @doc """
  Maps each of `sources` to the id of the document holding it.

  Sources with no document row are absent from the result — a file on a volume is reachable
  whether or not it was ever ingested, so a miss is an ordinary answer rather than an error.
  One query covers the whole list, which is what keeps a directory listing from running a
  lookup per file.
  """
  @spec ids_by_source([String.t()]) :: %{String.t() => integer()}
  def ids_by_source(sources) when is_list(sources) do
    sources
    |> list_by_sources()
    |> Map.new(&{&1.source, &1.id})
  end

  @doc """
  Lists all documents, ordered by most recently updated.
  """
  def list do
    from(d in __MODULE__, order_by: [desc: d.updated_at])
    |> Repo.all()
  end

  @doc """
  Deletes a document and its associated chunks (via cascade).
  """
  def delete(%__MODULE__{} = document) do
    Repo.delete(document)
  end

  @doc """
  Returns a query that bulk-renames document sources beginning with `old_prefix/`.
  Intended for use inside an `Ecto.Multi` — does not execute any DB call.
  """
  def rename_source_prefix_query(old_prefix, new_prefix) do
    from(d in __MODULE__,
      where: like(d.source, ^"#{old_prefix}/%"),
      update: [
        set: [
          source:
            fragment(
              "? || substring(source from char_length(?) + 1)",
              ^new_prefix,
              ^old_prefix
            ),
          updated_at: ^DateTime.utc_now()
        ]
      ]
    )
  end

  @doc """
  Builds an Ecto `dynamic` OR-condition matching documents whose source starts
  with any of the given prefixes (i.e. `source LIKE "prefix/%"`).
  """
  def source_prefix_conditions(prefixes) do
    prefixes
    |> Enum.map(fn prefix -> dynamic([d], like(d.source, ^"#{prefix}/%")) end)
    |> Enum.reduce(fn cond, acc -> dynamic([d], ^acc or ^cond) end)
  end

  # -- Private --

  # Derive title from source filename if not provided
  defp maybe_set_title(changeset) do
    case get_field(changeset, :title) do
      nil ->
        source = get_field(changeset, :source)

        if source do
          title = source |> Path.basename() |> Path.rootname()
          put_change(changeset, :title, title)
        else
          changeset
        end

      _ ->
        changeset
    end
  end
end
