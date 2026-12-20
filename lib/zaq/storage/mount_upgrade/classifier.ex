defmodule Zaq.Storage.MountUpgrade.Classifier do
  @moduledoc """
  Classifies complete legacy catalog trees against owner-resolved root evidence.

  Input contains `entries` (EntryCatalog rows, including tombstones), `mounts`
  (existing Mount descriptors), `roots` (volume/config_id/root_path/error maps),
  and `orphan_ids` (canonical UUIDs with no catalog row). The inventory caller must
  resolve filesystem roots through FileExplorer; this pure module performs no IO,
  registration, binding, permission mutation or notification.

  Legacy trees share their old volume namespace. One successful physical root is
  unambiguous unless active path identities conflict; duplicate config evidence
  for that same root is not a competing owner. Bound identities keep mount scope.
  Tombstones belong in full trees but cannot cause active-path collisions.

  Parent scope and direct-path checks prove strictly decreasing parent depth, so
  no general graph traversal can loop or silently truncate a tree. Damaged graphs,
  depth beyond 256 and oversized snapshots refuse classification. Current root
  evidence cannot prove historical remaps absent from the legacy schema. A result
  is only an inventory plan: the offline writer must freeze and revalidate it.
  """

  alias Zaq.Storage.{EntryCatalog, Mount, SourcePath}

  @max_entries 100_000
  @max_roots 10_000
  @max_depth 256

  @doc "Returns complete tree classifications and orphan diagnostics, or refuses an incomplete/unsafe snapshot."
  @spec classify(term()) :: {:ok, map()} | {:error, term()}
  def classify(%{entries: entries, roots: roots, mounts: mounts, orphan_ids: orphans})
      when is_list(entries) and is_list(roots) and is_list(mounts) and is_list(orphans) do
    with :ok <- validate_sizes(entries, roots, mounts, orphans),
         :ok <- validate_rows(entries, roots, mounts),
         :ok <- validate_orphans(orphans, entries),
         :ok <- validate_graph(entries, mounts) do
      mount_roots = Map.new(mounts, &{&1.id, &1.root_path})
      trees = legacy_trees(entries, roots)
      conflicts = path_conflicts(entries, trees, mount_roots)

      {:ok,
       %{
         trees: Enum.map(trees, &apply_conflicts(&1, Map.get(conflicts, &1.volume, []))),
         bound_entry_ids:
           entries |> Enum.reject(&is_nil(&1.mount_id)) |> Enum.map(& &1.id) |> Enum.sort(),
         orphan_ids: orphans |> Enum.uniq() |> Enum.sort()
       }}
    end
  end

  def classify(_snapshot), do: {:error, {:invalid_catalog_snapshot, :shape}}

  defp validate_sizes(entries, roots, mounts, orphans) do
    sizes = [
      {entries, @max_entries},
      {mounts, @max_entries},
      {orphans, @max_entries},
      {roots, @max_roots}
    ]

    if Enum.any?(sizes, fn {values, limit} -> length(values) > limit end),
      do: {:error, {:invalid_catalog_snapshot, :snapshot_limit}},
      else: :ok
  end

  defp validate_rows(entries, roots, mounts) do
    cond do
      not Enum.all?(entries, &valid_entry?/1) ->
        {:error, {:invalid_catalog_snapshot, :invalid_entry}}

      length(Enum.uniq_by(entries, & &1.id)) != length(entries) ->
        {:error, {:invalid_catalog_snapshot, :duplicate_entry_id}}

      not Enum.all?(mounts, &valid_mount?/1) ->
        {:error, {:invalid_catalog_snapshot, :invalid_mount}}

      length(Enum.uniq_by(mounts, & &1.id)) != length(mounts) ->
        {:error, {:invalid_catalog_snapshot, :duplicate_mount_id}}

      length(Enum.uniq_by(mounts, & &1.root_path)) != length(mounts) ->
        {:error, {:invalid_catalog_snapshot, :duplicate_mount_root}}

      not Enum.all?(roots, &valid_candidate?/1) ->
        {:error, {:invalid_catalog_snapshot, :invalid_root_descriptor}}

      true ->
        :ok
    end
  end

  defp valid_entry?(%EntryCatalog{} = entry) do
    uuid?(entry.id) and text?(entry.volume) and entry.kind in ["file", "directory"] and
      nullable_uuid?(entry.parent_id) and nullable_uuid?(entry.mount_id) and
      valid_tombstone?(entry.deleted_at)
  end

  defp valid_entry?(_entry), do: false
  defp valid_mount?(%Mount{id: id, root_path: root}), do: uuid?(id) and normalized_root?(root)
  defp valid_mount?(_mount), do: false
  defp uuid?(id), do: match?({:ok, ^id}, Ecto.UUID.cast(id))
  defp nullable_uuid?(nil), do: true
  defp nullable_uuid?(id), do: uuid?(id)
  defp valid_tombstone?(nil), do: true
  defp valid_tombstone?(%DateTime{}), do: true
  defp valid_tombstone?(_deleted_at), do: false

  defp text?(value),
    do:
      is_binary(value) and value != "" and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp normalized_root?(root) do
    text?(root) and Path.type(root) == :absolute and Path.expand(root) == root
  end

  defp valid_candidate?(%{volume: volume, config_id: config, root_path: root, error: error}) do
    text?(volume) and valid_config_id?(config) and valid_root_result?(root, error)
  end

  defp valid_candidate?(_candidate), do: false
  defp valid_config_id?(nil), do: true
  defp valid_config_id?(id) when is_integer(id), do: id > 0
  defp valid_config_id?(id), do: text?(id)
  defp valid_root_result?(_root, error) when is_boolean(error), do: false
  defp valid_root_result?(root, nil), do: normalized_root?(root)
  defp valid_root_result?(nil, error), do: is_atom(error)
  defp valid_root_result?(_root, _error), do: false

  defp validate_orphans(orphans, entries) do
    known = MapSet.new(entries, & &1.id)

    cond do
      not Enum.all?(orphans, &uuid?/1) ->
        {:error, {:invalid_catalog_snapshot, :invalid_orphan_identity}}

      Enum.any?(orphans, &MapSet.member?(known, &1)) ->
        {:error, {:invalid_catalog_snapshot, :orphan_catalog_conflict}}

      true ->
        :ok
    end
  end

  defp validate_graph(entries, mounts) do
    by_id = Map.new(entries, &{&1.id, &1})
    mount_ids = MapSet.new(mounts, & &1.id)

    entries
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce_while(:ok, fn entry, :ok ->
      case validate_entry_graph(entry, by_id, mount_ids) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_entry_graph(entry, by_id, mount_ids) do
    if entry.mount_id && not MapSet.member?(mount_ids, entry.mount_id) do
      {:error, {:invalid_catalog_snapshot, :unknown_mount}}
    else
      with :ok <- validate_path(entry), do: validate_parent(entry, by_id)
    end
  end

  defp validate_path(%{relative_path: "."}), do: :ok

  defp validate_path(entry) do
    path = entry.relative_path

    cond do
      not canonical_relative_path?(path) -> graph_error(entry, :invalid_relative_path)
      length(Path.split(path)) > @max_depth -> graph_error(entry, :depth_limit)
      true -> :ok
    end
  end

  defp canonical_relative_path?(path) do
    text?(path) and Path.type(path) == :relative and SourcePath.normalize_relative(path) == path and
      Enum.all?(Path.split(path), &(&1 not in [".", ".."])) and
      Enum.join(Path.split(path), "/") == path
  end

  defp validate_parent(%{relative_path: ".", parent_id: nil, kind: "directory"}, _by_id), do: :ok

  defp validate_parent(%{relative_path: "."} = entry, _by_id),
    do: graph_error(entry, :invalid_root)

  defp validate_parent(entry, by_id) do
    case Map.get(by_id, entry.parent_id) do
      nil -> graph_error(entry, :missing_parent)
      parent -> validate_parent_link(entry, parent)
    end
  end

  defp validate_parent_link(entry, parent) do
    cond do
      entry_scope(entry) != entry_scope(parent) ->
        graph_error(entry, :cross_scope_parent)

      parent.kind != "directory" ->
        graph_error(entry, :non_directory_parent)

      parent.relative_path != Path.dirname(entry.relative_path) ->
        graph_error(entry, :parent_path_mismatch)

      is_nil(entry.deleted_at) and not is_nil(parent.deleted_at) ->
        graph_error(entry, :deleted_parent)

      true ->
        :ok
    end
  end

  defp entry_scope(%{mount_id: nil, volume: volume}), do: {:legacy, volume}
  defp entry_scope(%{mount_id: id}), do: {:mount, id}
  defp graph_error(entry, reason), do: {:error, {:invalid_catalog_graph, entry.id, reason}}

  defp legacy_trees(entries, roots) do
    by_volume =
      roots
      |> Enum.map(&Map.take(&1, [:volume, :config_id, :root_path, :error]))
      |> Enum.uniq()
      |> Enum.group_by(& &1.volume)

    entries
    |> Enum.filter(&is_nil(&1.mount_id))
    |> Enum.group_by(& &1.volume)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {volume, entries} ->
      candidates =
        by_volume
        |> Map.get(volume, [])
        |> Enum.sort_by(&{to_string(&1.config_id), &1.config_id, &1.root_path, &1.error})

      {status, reason, root} = tree_owner(candidates)

      %{
        volume: volume,
        entry_ids: entries |> Enum.map(& &1.id) |> Enum.sort(),
        status: status,
        reason: reason,
        root_path: root,
        candidates: candidates,
        conflicts: []
      }
    end)
  end

  defp tree_owner([]), do: {:ambiguous, :missing_root, nil}

  defp tree_owner(candidates) do
    if Enum.any?(candidates, &(not is_nil(&1.error))) do
      {:ambiguous, :unresolved_root, nil}
    else
      case candidates |> Enum.map(& &1.root_path) |> Enum.uniq() do
        [root] -> {:unambiguous, :unique_root, root}
        _roots -> {:ambiguous, :multiple_roots, nil}
      end
    end
  end

  defp path_conflicts(entries, trees, mount_roots) do
    clean_roots =
      trees |> Enum.filter(&(&1.status == :unambiguous)) |> Map.new(&{&1.volume, &1.root_path})

    live = Enum.filter(entries, &is_nil(&1.deleted_at))

    mounted =
      live
      |> Enum.reject(&is_nil(&1.mount_id))
      |> Enum.group_by(&{Map.fetch!(mount_roots, &1.mount_id), &1.relative_path})

    live
    |> Enum.filter(&(is_nil(&1.mount_id) and Map.has_key?(clean_roots, &1.volume)))
    |> Enum.group_by(&{Map.fetch!(clean_roots, &1.volume), &1.relative_path})
    |> Enum.reduce(%{}, fn {coordinate, legacy}, conflicts ->
      record_path_conflict(coordinate, legacy, Map.get(mounted, coordinate, []), conflicts)
    end)
  end

  defp record_path_conflict({_root, path}, legacy, mounted, conflicts) do
    if length(legacy) > 1 or mounted != [] do
      detail = %{
        relative_path: path,
        entry_ids: legacy |> Enum.map(& &1.id) |> Enum.sort(),
        mounted_entry_ids: mounted |> Enum.map(& &1.id) |> Enum.sort()
      }

      legacy
      |> Enum.map(& &1.volume)
      |> Enum.uniq()
      |> Enum.reduce(conflicts, fn volume, conflicts ->
        Map.update(conflicts, volume, [detail], &[detail | &1])
      end)
    else
      conflicts
    end
  end

  defp apply_conflicts(tree, []), do: tree

  defp apply_conflicts(tree, conflicts) do
    %{
      tree
      | status: :ambiguous,
        reason: :catalog_path_conflict,
        root_path: nil,
        conflicts: Enum.sort_by(conflicts, & &1.relative_path)
    }
  end
end
