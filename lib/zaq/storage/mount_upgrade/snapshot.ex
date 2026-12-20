defmodule Zaq.Storage.MountUpgrade.Snapshot do
  @moduledoc """
  Collects persisted Disk ownership and grant facts for the offline mount upgrade.

  Reads only volume-related connector fields, including disabled and archived
  configs. Storage owns classification and physical path verification; Ingestion
  owns indexed source parsing and grant association. Canonical missing UUIDs share
  the classifier's explicit orphan identities. Unsupported or contradictory index
  references refuse the complete snapshot, including errors on affected rows.

  This is a local maintenance read, not an Action or agent tool. It loads no
  connector tokens, opaque metadata or content, and changes no data. Reads are
  limited to 100,000 rows per catalog/mount/storage-grant table and 10,000 configs;
  excess input is refused rather than truncated. An unlocked collection is only
  preflight: the offline executor must freeze writers and collect again before
  binding, revocation and durable report recording.
  """

  import Ecto.Query

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Ingestion
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Repo
  alias Zaq.Storage.{EntryCatalog, FileExplorer, Mount, SourcePath, VolumeConfig}
  alias Zaq.Storage.MountUpgrade.PathInventory

  @max_rows 100_000
  @max_configs 10_000
  @ownership_reasons [
    :missing_root,
    :multiple_roots,
    :unresolved_root,
    :catalog_path_conflict,
    :orphan_identity
  ]

  @doc "Collects a complete, sanitized snapshot or returns an explicit refusal without mutation."
  @spec collect(keyword()) :: {:ok, map()} | {:error, term()}
  def collect(opts \\ []) do
    Repo.transaction(fn ->
      with {:ok, configs} <- configs(),
           {:ok, roots} <- roots(configs, opts),
           {:ok, entries} <- bounded(from(e in EntryCatalog, order_by: e.id)),
           {:ok, mounts} <- bounded(from(m in Mount, order_by: m.id)),
           {:ok, grants} <-
             bounded(
               from(p in ResourcePermission,
                 where: p.resource_type == "storage_entry",
                 order_by: p.id
               )
             ),
           snapshot = %{
             entries: entries,
             mounts: mounts,
             roots: roots,
             orphan_ids: grant_orphans(entries, grants)
           },
           {:ok, result} <- classify_sources(snapshot),
           :ok <- resolved_index?(result.indexed) do
        Map.merge(result, %{configs: configs, storage_grants: grants})
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp configs do
    from(c in ChannelConfig,
      where: c.provider == "disk",
      order_by: c.id,
      select: %{
        id: c.id,
        kind: c.kind,
        enabled: c.enabled,
        archived_at: c.archived_at,
        volumes: fragment("?->'volumes'", c.settings),
        default_volume: fragment("?->'default_volume'", c.settings)
      }
    )
    |> bounded(@max_configs)
    |> case do
      {:ok, configs} -> normalize_configs(configs)
      error -> error
    end
  end

  defp normalize_configs(configs) do
    Enum.reduce_while(configs, {:ok, []}, fn config, {:ok, collected} ->
      if valid_config_shape?(config) do
        settings =
          VolumeConfig.normalize_settings(%{
            "volumes" => config.volumes,
            "default_volume" => config.default_volume
          })

        config = %{
          config
          | volumes: settings["volumes"],
            default_volume: settings["default_volume"]
        }

        {:cont, {:ok, [config | collected]}}
      else
        {:halt, {:error, {:invalid_disk_config, config.id}}}
      end
    end)
    |> case do
      {:ok, configs} ->
        if Enum.sum(Enum.map(configs, &length(&1.volumes))) > @max_configs,
          do: {:error, {:invalid_catalog_snapshot, :snapshot_limit}},
          else: {:ok, Enum.reverse(configs)}

      error ->
        error
    end
  end

  defp valid_config_shape?(config) do
    is_list(config.volumes) and
      Enum.all?(config.volumes, fn
        %{"name" => name, "path" => path} -> is_binary(name) and is_binary(path)
        _volume -> false
      end) and (is_nil(config.default_volume) or is_binary(config.default_volume))
  end

  defp roots(configs, opts) do
    Enum.reduce_while(configs, {:ok, []}, fn config, {:ok, roots} ->
      settings = %{"volumes" => config.volumes, "default_volume" => config.default_volume}

      case VolumeConfig.opts_for_channel_config(%{settings: settings}, opts) do
        {:ok, runtime_opts} ->
          candidates =
            runtime_opts
            |> FileExplorer.list_volumes()
            |> Map.keys()
            |> Enum.sort()
            |> Enum.map(&root_candidate(config.id, &1, runtime_opts))

          {:cont, {:ok, roots ++ candidates}}

        {:error, _reason} ->
          {:halt, {:error, {:invalid_disk_config, config.id}}}
      end
    end)
  end

  defp root_candidate(config_id, volume, opts) do
    case FileExplorer.resolve_root(volume, opts) do
      {:ok, root} -> %{config_id: config_id, volume: volume, root_path: root, error: nil}
      {:error, reason} -> %{config_id: config_id, volume: volume, root_path: nil, error: reason}
    end
  end

  defp bounded(query, limit \\ @max_rows) do
    rows = query |> limit(^(limit + 1)) |> Repo.all()

    if length(rows) > limit,
      do: {:error, {:invalid_catalog_snapshot, :snapshot_limit}},
      else: {:ok, rows}
  end

  defp grant_orphans(entries, grants) do
    known = MapSet.new(entries, & &1.id)

    grants
    |> Enum.map(& &1.resource_id)
    |> Enum.reject(&MapSet.member?(known, &1))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp classify_sources(snapshot) do
    with {:ok, result} <- classify_snapshot(snapshot) do
      orphans =
        Enum.uniq(snapshot.orphan_ids ++ indexed_orphans(snapshot.entries, result.indexed))
        |> Enum.sort()

      if orphans == snapshot.orphan_ids do
        {:ok, result}
      else
        classify_snapshot(%{snapshot | orphan_ids: orphans})
      end
    end
  end

  defp classify_snapshot(snapshot) do
    with {:ok, paths} <- PathInventory.inventory(snapshot),
         {:ok, indexed} <- indexed(snapshot, paths.classification) do
      {:ok, snapshot |> Map.merge(paths) |> Map.put(:indexed, indexed)}
    end
  end

  defp indexed(snapshot, classification) do
    trees = Map.new(classification.trees, &{&1.volume, &1})
    mounts = Map.new(snapshot.mounts, &{&1.id, &1.root_path})
    entries = Enum.map(snapshot.entries, &classified_source(&1, snapshot.roots, trees, mounts))

    orphans =
      Enum.map(classification.orphan_ids, fn id ->
        %{
          entry_id: id,
          provider: "disk",
          status: :ambiguous,
          reason: :orphan_identity,
          references: [],
          legacy_sources: []
        }
      end)

    Ingestion.inventory_source_permissions(%{providers: ["disk"], entries: entries ++ orphans})
  end

  defp classified_source(entry, roots, trees, mounts) do
    tree =
      if is_nil(entry.mount_id),
        do: Map.fetch!(trees, entry.volume),
        else: %{status: :unambiguous, reason: :bound_identity}

    candidates =
      Enum.filter(roots, fn root ->
        root.volume == entry.volume and
          (is_nil(entry.mount_id) or root.root_path == Map.fetch!(mounts, entry.mount_id))
      end)

    source = SourcePath.build_source(entry.volume, entry.relative_path)

    references =
      Enum.map(candidates, &%{config_id: &1.config_id, file_id: source})
      |> Enum.uniq()
      |> Enum.sort()

    legacy_sources =
      if String.contains?(source, "/") and (is_nil(entry.mount_id) or candidates != []),
        do: [source],
        else: []

    %{
      entry_id: entry.id,
      provider: "disk",
      status: tree.status,
      reason: tree.reason,
      references: references,
      legacy_sources: legacy_sources
    }
  end

  defp indexed_orphans(entries, indexed) do
    known = MapSet.new(entries, & &1.id)

    (indexed.documents ++ indexed.unresolved)
    |> Enum.flat_map(& &1.references)
    |> Enum.filter(&(&1.provider == "disk" and canonical_uuid?(&1.file_id)))
    |> Enum.map(& &1.file_id)
    |> Enum.reject(&MapSet.member?(known, &1))
  end

  defp canonical_uuid?(id), do: match?({:ok, ^id}, Ecto.UUID.cast(id))

  defp resolved_index?(indexed) do
    invalid =
      Enum.filter(indexed.documents, fn row ->
        Enum.any?(row.reasons, &(&1 not in @ownership_reasons))
      end)

    case Enum.sort_by(indexed.unresolved ++ invalid, & &1.document_id) do
      [] -> :ok
      rows -> {:error, {:unresolved_indexed_sources, rows}}
    end
  end
end
