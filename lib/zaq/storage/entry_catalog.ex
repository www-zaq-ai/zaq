defmodule Zaq.Storage.EntryCatalog do
  @moduledoc """
  Stable identities for files and folders discovered on mounted Storage volumes.

  The catalog is Storage-owned. Paths and names can change, but ZAQ-managed
  renames update the catalog row so callers keep the same stable record id.
  External moves are treated as delete/create because the filesystem path is the
  only portable identity available across all supported mounts.

  Mounted operations use a Storage mount namespace, while entry UUIDs remain the
  permission targets. Volume-only operations address unresolved legacy rows and
  cannot adopt or modify a mounted entry. Legacy reconciliation is a separate
  upgrade operation, not a side effect of discovery.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias Zaq.Repo
  alias Zaq.Storage.Mount
  alias Zaq.Storage.SourcePath

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "storage_entries" do
    field :volume, :string
    field :relative_path, :string
    field :kind, :string
    field :deleted_at, :utc_datetime

    belongs_to :parent, __MODULE__
    belongs_to :mount, Mount

    timestamps(type: :utc_datetime)
  end

  @required ~w(volume relative_path kind)a
  @max_ancestry_depth 256
  @revision_version "storage-ancestry-v1"

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, @required ++ [:parent_id, :deleted_at])
    |> validate_required(@required)
    |> validate_inclusion(:kind, ["file", "directory"])
    |> unique_constraint([:volume, :relative_path], name: :storage_entries_active_path_index)
    |> unique_constraint([:mount_id, :relative_path],
      name: :storage_entries_active_mount_path_index
    )
    |> foreign_key_constraint(:mount_id)
    |> foreign_key_constraint(:parent_id, name: :storage_entries_parent_mount_fkey)
  end

  @doc """
  Binds an already-verified complete legacy tree inside the offline writer transaction.

  The caller owns classification, filesystem verification and table-level writer
  exclusion. This local maintenance seam rejects partial/adopted trees and mismatched
  roots; it never infers ownership or changes UUIDs, parent IDs, paths or grants.
  One statement binds parents and children together for mount foreign-key integrity.
  """
  @spec bind_legacy_tree(map(), Mount.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def bind_legacy_tree(
        %{status: :unambiguous, volume: volume, entry_ids: ids, root_path: root},
        %Mount{} = mount
      )
      when is_list(ids) and ids != [] and root == mount.root_path do
    if Repo.in_transaction?() do
      Repo.transaction(fn -> bind_complete_tree!(volume, ids, mount) end)
    else
      {:error, :transaction_required}
    end
  end

  def bind_legacy_tree(_tree, _mount), do: {:error, :invalid_legacy_binding}

  defp bind_complete_tree!(volume, ids, mount) do
    query = from e in __MODULE__, where: e.volume == ^volume and is_nil(e.mount_id)
    current_ids = Repo.all(from e in query, select: e.id, order_by: e.id)
    if current_ids != Enum.sort(ids), do: Repo.rollback(:incomplete_legacy_tree)

    {count, _} =
      Repo.update_all(query, set: [mount_id: mount.id, updated_at: DateTime.utc_now(:second)])

    if count != length(ids), do: Repo.rollback(:stale_catalog_tree)
    count
  end

  @doc "Returns or creates the stable identity for the given live storage path."
  def ensure(volume, relative_path, kind) when is_binary(volume) and is_binary(relative_path) do
    normalized = normalize(relative_path)

    case get_active(volume, normalized) do
      %__MODULE__{} = entry -> {:ok, entry}
      nil -> insert_entry(volume, volume, normalized, kind)
    end
  end

  @doc "Returns or creates a mounted identity; volume is a display label, not its namespace."
  def ensure(%Mount{id: id} = mount, volume, relative_path, kind)
      when is_binary(id) and is_binary(volume) and is_binary(relative_path) do
    with {:ok, path} <- mounted_path(relative_path) do
      expected_kind = to_string(kind)

      case get_active(mount, path) do
        %__MODULE__{kind: ^expected_kind} = entry -> {:ok, entry}
        %__MODULE__{} -> {:error, :source_type_changed}
        nil -> insert_entry(mount, volume, path, kind)
      end
    end
  end

  def get_active(%Mount{id: id} = mount, relative_path) when is_binary(id) do
    case mounted_path(relative_path) do
      {:ok, path} -> Repo.one(from e in active_entries(mount), where: e.relative_path == ^path)
      {:error, _reason} -> nil
    end
  end

  def get_active(volume, relative_path) when is_binary(volume) and is_binary(relative_path) do
    path = normalize(relative_path)

    Repo.one(from e in active_entries(volume), where: e.relative_path == ^path)
  end

  def by_id(id) when is_binary(id) do
    Repo.one(from(e in __MODULE__, where: e.id == ^id and is_nil(e.deleted_at)))
  end

  @doc "Returns an active entry only when it belongs to the selected mount."
  def by_id(%Mount{id: mount_id} = mount, id) when is_binary(mount_id) and is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from e in active_entries(mount), where: e.id == ^id)
      :error -> nil
    end
  end

  @doc """
  Verifies an active entry's complete directory ancestry in one mounted namespace.

  Returns nearest-parent-first UUIDs and an opaque revision of the entry and its
  parent edges. Paths, labels and timestamps do not affect the revision. Missing,
  deleted, unbound or foreign targets return `:not_found`; broken chains return
  `:invalid_ancestry`, and chains or paths over 256 links/segments return
  `:ancestry_limit`. This does not authorize access or verify the filesystem.
  """
  @spec verified_ancestry(Mount.t(), String.t()) ::
          {:ok,
           %{
             entry_id: String.t(),
             parent_id: String.t() | nil,
             ancestor_ids: [String.t()],
             parent_revision: String.t()
           }}
          | {:error, :not_found | :invalid_ancestry | :ancestry_limit}
  def verified_ancestry(%Mount{id: mount_id}, entry_id) when is_binary(mount_id) do
    case Ecto.UUID.dump(entry_id) do
      {:ok, uuid} ->
        %{rows: rows} =
          Repo.query!(
            """
            WITH RECURSIVE chain(id, parent_id, kind, relative_path, mount_id, deleted_at, depth, visited) AS (
              SELECT id, parent_id, kind, relative_path, mount_id, deleted_at, 0, ARRAY[id]
              FROM storage_entries
              WHERE id = $1 AND mount_id = $2 AND deleted_at IS NULL
              UNION ALL
              SELECT parent.id, parent.parent_id, parent.kind, parent.relative_path,
                     parent.mount_id, parent.deleted_at, chain.depth + 1,
                     chain.visited || parent.id
              FROM chain
              JOIN storage_entries parent ON parent.id = chain.parent_id
              WHERE chain.depth < $3 AND NOT parent.id = ANY(chain.visited)
            )
            SELECT id::text, parent_id::text, kind, relative_path, mount_id::text,
                   deleted_at, depth
            FROM chain ORDER BY depth
            """,
            [uuid, Ecto.UUID.dump!(mount_id), @max_ancestry_depth]
          )

        verify_chain(rows, mount_id)

      :error ->
        {:error, :not_found}
    end
  end

  defp verify_chain([], _mount_id), do: {:error, :not_found}

  defp verify_chain(rows, mount_id) do
    entries =
      Enum.map(rows, fn [id, parent_id, kind, path, owner, deleted_at, depth] ->
        %{
          id: id,
          parent_id: parent_id,
          kind: kind,
          path: path,
          mount_id: owner,
          deleted_at: deleted_at,
          depth: depth
        }
      end)

    with :ok <- validate_catalog_rows(entries, mount_id),
         :ok <- validate_chain_termination(entries),
         true <- coherent_edges?(entries) do
      verified_chain(entries, mount_id)
    else
      false -> {:error, :invalid_ancestry}
      {:error, _reason} = error -> error
    end
  end

  defp validate_catalog_rows(entries, mount_id) do
    cond do
      Enum.any?(entries, &(&1.mount_id != mount_id or &1.deleted_at != nil)) ->
        {:error, :invalid_ancestry}

      Enum.any?(entries, &(not canonical_catalog_path?(&1.path))) ->
        {:error, :invalid_ancestry}

      Enum.any?(entries, &(&1.kind not in ["file", "directory"])) ->
        {:error, :invalid_ancestry}

      Enum.any?(entries, &(length(Path.split(&1.path)) > @max_ancestry_depth)) ->
        {:error, :ancestry_limit}

      true ->
        :ok
    end
  end

  defp validate_chain_termination(entries) do
    last = List.last(entries)
    ids = Enum.map(entries, & &1.id)

    cond do
      last.parent_id in ids or Enum.uniq(ids) != ids ->
        {:error, :invalid_ancestry}

      last.depth == @max_ancestry_depth and last.parent_id != nil ->
        {:error, :ancestry_limit}

      last.path != "." or last.kind != "directory" or last.parent_id != nil ->
        {:error, :invalid_ancestry}

      true ->
        :ok
    end
  end

  defp verified_chain([target | ancestors] = entries, mount_id) do
    revision_edges = Enum.map(entries, &[&1.id, &1.parent_id, &1.kind])

    revision =
      [@revision_version, mount_id | revision_edges]
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    {:ok,
     %{
       entry_id: target.id,
       parent_id: target.parent_id,
       ancestor_ids: Enum.map(ancestors, & &1.id),
       parent_revision: revision
     }}
  end

  defp canonical_catalog_path?(path) when is_binary(path) do
    mounted_path(path) == {:ok, path}
  end

  defp canonical_catalog_path?(_path), do: false

  defp coherent_edges?([%{path: ".", kind: "directory", parent_id: nil}]), do: true

  defp coherent_edges?([child, parent | rest]) do
    child.path != "." and parent.kind == "directory" and
      child.parent_id == parent.id and Path.dirname(child.path) == parent.path and
      coherent_edges?([parent | rest])
  end

  defp coherent_edges?(_entries), do: false

  @doc "Returns active ancestors from nearest parent to root."
  def ancestors(id) when is_binary(id) do
    ancestors_many([id]) |> Map.get(id, [])
  end

  @doc "Returns active ancestors from nearest parent to root for many entries."
  def ancestors_many(ids) when is_list(ids) do
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      uuid_ids = Enum.map(ids, &Ecto.UUID.dump!/1)

      %{rows: rows} =
        Repo.query!(
          """
          WITH RECURSIVE ancestors(target_id, id, parent_id, depth) AS (
            SELECT child.id, parent.id, parent.parent_id, 1
            FROM storage_entries child
            JOIN storage_entries parent
              ON parent.id = child.parent_id AND parent.deleted_at IS NULL
            WHERE child.id = ANY($1::uuid[]) AND child.deleted_at IS NULL
            UNION ALL
            SELECT ancestors.target_id, parent.id, parent.parent_id, ancestors.depth + 1
            FROM ancestors
            JOIN storage_entries parent
              ON parent.id = ancestors.parent_id AND parent.deleted_at IS NULL
          )
          SELECT target_id::text, id::text, parent_id::text, depth
          FROM ancestors
          ORDER BY target_id, depth
          """,
          [uuid_ids]
        )

      rows
      |> Enum.group_by(fn [target_id, _id, _parent_id, _depth] -> target_id end, fn [
                                                                                      _target_id,
                                                                                      id,
                                                                                      parent_id,
                                                                                      _depth
                                                                                    ] ->
        %__MODULE__{id: id, parent_id: parent_id}
      end)
      |> then(fn ancestors_by_id -> Map.new(ids, &{&1, Map.get(ancestors_by_id, &1, [])}) end)
    end
  end

  @doc "Returns active descendants for an entry, excluding the entry itself."
  def descendants(id) when is_binary(id) do
    case by_id(id) do
      nil -> []
      entry -> descendants_for(entry)
    end
  end

  def rename(%Mount{} = mount, old_relative_path, new_relative_path) do
    with {:ok, old_path} <- mounted_path(old_relative_path),
         {:ok, new_path} <- mounted_path(new_relative_path),
         %__MODULE__{} = entry <- get_active(mount, old_path) || {:error, :not_found},
         :ok <- validate_mounted_move(old_path, new_path) do
      rename_with_descendants(entry, mount, old_path, new_path)
    end
  end

  def rename(volume, old_relative_path, new_relative_path) when is_binary(volume) do
    old_relative_path = normalize(old_relative_path)
    new_relative_path = normalize(new_relative_path)

    with %__MODULE__{} = entry <- get_active(volume, old_relative_path) || {:error, :not_found} do
      rename_with_descendants(entry, volume, old_relative_path, new_relative_path)
    end
  end

  defp rename_with_descendants(entry, scope, old_relative_path, new_relative_path) do
    Repo.transaction(fn ->
      parent_id =
        case parent_id(scope, entry.volume, new_relative_path) do
          {:ok, id} -> id
          {:error, reason} -> Repo.rollback(reason)
        end

      renamed = rename_entry!(entry, new_relative_path, parent_id)

      if renamed.kind == "directory" do
        rename_descendants(scope, old_relative_path, new_relative_path)
      end

      renamed
    end)
  end

  defp rename_entry!(entry, new_relative_path, parent_id) do
    entry
    |> changeset(%{relative_path: new_relative_path, parent_id: parent_id})
    |> Repo.update()
    |> case do
      {:ok, renamed} -> renamed
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp rename_descendants(scope, old_relative_path, new_relative_path) do
    from(e in active_entries(scope),
      where: fragment("starts_with(?, ?)", e.relative_path, ^"#{old_relative_path}/"),
      update: [
        set: [
          relative_path:
            fragment(
              "? || substring(relative_path from char_length(?) + 1)",
              ^new_relative_path,
              ^old_relative_path
            ),
          updated_at: ^DateTime.utc_now(:second)
        ]
      ]
    )
    |> Repo.update_all([])
  end

  def tombstone(%Mount{} = mount, relative_path) do
    with {:ok, path} <- mounted_path(relative_path) do
      tombstone_entries(subtree_entries(mount, path))
    end
  end

  def tombstone(volume, relative_path) when is_binary(volume) do
    prefix = normalize(relative_path)
    tombstone_entries(subtree_entries(volume, prefix))
  end

  defp tombstone_entries(query) do
    now = DateTime.utc_now(:second)

    Repo.update_all(query, set: [deleted_at: now, updated_at: now])

    :ok
  end

  defp insert_entry(scope, volume, relative_path, kind) do
    with {:ok, parent_id} <- parent_id(scope, volume, relative_path) do
      insert_opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

      %__MODULE__{}
      |> changeset(%{
        volume: volume,
        relative_path: relative_path,
        kind: to_string(kind),
        parent_id: parent_id
      })
      |> put_mount(scope)
      |> Repo.insert(insert_opts)
      |> case do
        {:ok, entry} ->
          {:ok, entry}

        {:error, changeset} ->
          recover_insert_error(scope, relative_path, changeset)
      end
    end
  end

  defp recover_insert_error(%Mount{} = mount, path, changeset) do
    conflict? =
      Enum.any?(changeset.errors, fn {_field, {_message, meta}} ->
        Keyword.get(meta, :constraint) == :unique
      end)

    if conflict? do
      case get_active(mount, path) do
        %__MODULE__{} = entry -> {:ok, entry}
        nil -> {:error, :not_found}
      end
    else
      {:error, changeset}
    end
  end

  defp recover_insert_error(volume, path, %{errors: [{field, _}]})
       when field in [:volume, :relative_path],
       do: {:ok, get_active(volume, path)}

  defp recover_insert_error(_volume, _path, changeset), do: {:error, changeset}

  defp parent_id(_scope, _volume, "."), do: {:ok, nil}
  defp parent_id(_scope, _volume, ""), do: {:ok, nil}

  defp parent_id(scope, volume, relative_path) do
    parent_path = relative_path |> Path.dirname() |> normalize()

    if parent_path == relative_path do
      {:ok, nil}
    else
      with {:ok, parent} <- ensure_parent(scope, volume, parent_path) do
        {:ok, parent.id}
      end
    end
  end

  defp descendants_for(%__MODULE__{} = entry) do
    scope = if entry.mount_id, do: %Mount{id: entry.mount_id}, else: entry.volume
    path = entry.relative_path
    prefix = normalize(path)

    from(e in subtree_entries(scope, prefix), where: e.id != ^entry.id)
    |> Repo.all()
  end

  defp ensure_parent(%Mount{} = mount, volume, path), do: ensure(mount, volume, path, :directory)
  defp ensure_parent(_scope, volume, path), do: ensure(volume, path, :directory)

  defp put_mount(changeset, %Mount{id: id}), do: put_change(changeset, :mount_id, id)
  defp put_mount(changeset, _volume), do: changeset

  defp active_entries(%Mount{id: id}) do
    from e in __MODULE__, where: e.mount_id == ^id and is_nil(e.deleted_at)
  end

  defp active_entries(volume) when is_binary(volume) do
    from e in __MODULE__,
      where: e.volume == ^volume and is_nil(e.mount_id) and is_nil(e.deleted_at)
  end

  defp subtree_entries(%Mount{} = mount, "."), do: active_entries(mount)

  defp subtree_entries(scope, path) do
    from e in active_entries(scope),
      where:
        e.relative_path == ^path or fragment("starts_with(?, ?)", e.relative_path, ^"#{path}/")
  end

  defp mounted_path(path) when is_binary(path) do
    if String.valid?(path) and Path.type(path) != :absolute and
         not String.contains?(path, <<0>>) and ".." not in Path.split(path) do
      parts = path |> SourcePath.normalize_relative() |> Path.split() |> Enum.reject(&(&1 == "."))
      {:ok, if(parts == [], do: ".", else: Path.join(parts))}
    else
      {:error, :invalid_storage_path}
    end
  end

  defp mounted_path(_path), do: {:error, :invalid_storage_path}

  defp validate_mounted_move(path, path), do: :ok

  defp validate_mounted_move(old_path, new_path) do
    if old_path == "." or new_path == "." or String.starts_with?(new_path, old_path <> "/") do
      {:error, :invalid_storage_move}
    else
      :ok
    end
  end

  defp normalize(nil), do: "."
  defp normalize(""), do: "."
  defp normalize(path), do: SourcePath.normalize_relative(path)
end
