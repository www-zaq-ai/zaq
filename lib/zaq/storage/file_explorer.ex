defmodule Zaq.Storage.FileExplorer do
  @moduledoc """
  Interacts with mounted storage volumes.
  Lists directories/files, gets file info, and handles uploads to the base path.

  Supports both single-volume (legacy `base_path`) and multi-volume (`volumes` map)
  configurations. All single-argument functions remain unchanged for backward compat.
  Volume-aware variants accept a `volume_name` as the first argument.
  """

  require Logger

  alias Zaq.Config
  alias Zaq.Repo
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.FileExplorer.Entry
  alias Zaq.Storage.Mount
  alias Zaq.Storage.SourcePath

  @max_symlink_hops 40

  @doc """
  Returns the configured base path for ingestion files.
  """
  def base_path(opts \\ []), do: storage_config(opts)[:base_path] || "priv/documents"

  @doc """
  Returns all configured volumes as `%{name => abs_path}`.

  If a `volumes` map is configured and non-empty, returns it (with expanded paths).
  Otherwise derives a `"default"` volume from `base_path`.
  """
  def list_volumes(opts \\ []) do
    config = storage_config(opts)
    volumes = Keyword.get(config, :volumes, %{})

    if map_size(volumes) > 0 do
      Map.new(volumes, fn {k, v} -> {k, Path.expand(v)} end)
    else
      %{"default" => Path.expand(base_path(opts))}
    end
  end

  @doc "Resolves a configured volume's physical directory and its persistent mount namespace."
  def resolve_mount(volume, opts \\ [])

  def resolve_mount(volume, opts) when is_binary(volume) and volume != "" do
    with {:ok, physical_root} <- resolve_root(volume, opts) do
      Mount.ensure(physical_root)
    end
  end

  def resolve_mount(_volume, _opts), do: {:error, :invalid_volume}

  @doc "Verifies a configured physical root without registering mounts or adopting catalog rows."
  @spec resolve_root(term(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_root(volume, opts \\ [])

  def resolve_root(volume, opts) when is_binary(volume) and volume != "" do
    with {:ok, root} <- Map.fetch(list_volumes(opts), volume),
         {:ok, physical_root} <- physical_path(root, @max_symlink_hops),
         {:ok, stat} <- File.stat(physical_root),
         true <- stat.type == :directory do
      {:ok, physical_root}
    else
      :error -> {:error, :unknown_volume}
      false -> {:error, :not_a_directory}
      error -> error
    end
  end

  def resolve_root(_volume, _opts), do: {:error, :invalid_volume}

  @doc """
  Inspects a path under a verified physical root without catalog or mount writes.

  Returns the root, normalized physical relative path and current kind (`:file`,
  `:directory`, `:missing` or another filesystem type). Missing paths are explicit;
  containment, Unicode-spelling and symlink errors are not treated as absence.
  This read-only observation does not freeze filesystem writers.
  """
  @spec inspect_root_path(term(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def inspect_root_path(volume, path, opts \\ [])

  def inspect_root_path(volume, path, opts) when is_binary(path) do
    if String.valid?(path) and not String.contains?(path, <<0>>) do
      with {:ok, root} <- resolve_root(volume, opts),
           {:ok, physical} <- path_within_root(root, path),
           {:ok, kind} <- path_kind(physical) do
        {:ok,
         %{
           root_path: root,
           relative_path: physical |> Path.relative_to(root) |> SourcePath.normalize_relative(),
           kind: kind
         }}
      end
    else
      {:error, :invalid_path}
    end
  end

  def inspect_root_path(_volume, _path, _opts), do: {:error, :invalid_path}

  defp path_kind(path) do
    case File.stat(path) do
      {:ok, %{type: :regular}} -> {:ok, :file}
      {:ok, %{type: kind}} -> {:ok, kind}
      {:error, :enoent} -> {:ok, :missing}
      error -> error
    end
  end

  @doc "Resolves bytes only while an entry still belongs to the selected configured mount."
  def resolve_entry_path(%Entry{} = entry, opts \\ []) do
    with {:ok, mount, path} <- resolve_mounted_path(entry.volume, entry.relative_path, opts),
         true <- mount.id == entry.mount_id do
      {:ok, path}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  @doc "Resolves a path to its physical location inside the configured mount."
  def resolve_mounted_path(volume, path, opts) do
    with {:ok, mount} <- resolve_mount(volume, opts),
         true <- Keyword.get(opts, :expected_mount_id, mount.id) == mount.id,
         {:ok, full_path} <- path_within_mount(mount, path) do
      {:ok, mount, full_path}
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp path_within_mount(mount, path) do
    path_within_root(mount.root_path, path)
  end

  defp path_within_root(root, path) do
    full = Path.expand(Path.join(root, path))

    with true <- inside_path?(full, root),
         {:ok, spelling} <- resolve_filesystem_spelling(root, full),
         {:ok, physical} <- physical_path(spelling, @max_symlink_hops),
         true <- inside_path?(physical, root) do
      {:ok, physical}
    else
      false -> {:error, :path_traversal}
      error -> error
    end
  end

  defp physical_path(_path, remaining_links) when remaining_links < 0, do: {:error, :eloop}

  defp physical_path(path, remaining_links) do
    [root | parts] = Path.split(Path.expand(path))
    physical_segments(root, parts, remaining_links)
  end

  defp physical_segments(current, [], _remaining_links), do: {:ok, current}

  defp physical_segments(current, [part | rest], remaining_links) do
    candidate = Path.join(current, part)

    case File.lstat(candidate) do
      {:ok, %{type: :symlink}} ->
        with {:ok, target} <- File.read_link(candidate) do
          target = Path.expand(target, current)
          physical_path(Path.join([target | rest]), remaining_links - 1)
        end

      {:ok, _stat} ->
        physical_segments(candidate, rest, remaining_links)

      {:error, :enoent} ->
        {:ok, Path.join([candidate | rest])}

      error ->
        error
    end
  end

  @doc """
  Returns `true` when at least one volume is explicitly configured.

  This is **not** `list_volumes/0 != %{}` — `list_volumes/0` synthesizes a `"default"`
  volume from `base_path` and therefore can never be empty. That synthesized entry is a
  fallback so single-volume deployments keep working; it does not mean an operator has
  connected a volume. Callers that must refuse an action when nothing is mounted (the BO
  skill-resources upload) need this predicate, not the map.
  """
  def volumes_configured?(opts \\ []) do
    storage_config(opts)
    |> Keyword.get(:volumes, %{})
    |> map_size() > 0
  end

  @doc """
  Resolves a relative path against the base path (single-volume, legacy).
  Rejects path traversal attempts (e.g. `..`).

  When volumes are configured, automatically detects if the first path segment
  is a known volume name and delegates to the volume-aware `resolve_path/2`.
  This allows preview and file-serving URLs like `/bo/preview/documents/file.pdf`
  to work correctly when `documents` is a configured volume.
  """
  def resolve_path(relative_path), do: resolve_path(relative_path, [])

  def resolve_path(relative_path, opts) when is_list(opts) do
    config = storage_config(opts)
    configured_volumes = Keyword.get(config, :volumes, %{})

    if map_size(configured_volumes) > 0 do
      case Path.split(relative_path) do
        [vol | rest] when rest != [] and is_map_key(configured_volumes, vol) ->
          resolve_path(vol, Path.join(rest), opts)

        _ ->
          resolve_path_against_base(relative_path, opts)
      end
    else
      # list_volumes() synthesizes "default" when no volumes are configured; strip it here so paths resolve correctly.
      case Path.split(relative_path) do
        ["default" | rest] when rest != [] -> resolve_path_against_base(Path.join(rest), opts)
        _ -> resolve_path_against_base(relative_path, opts)
      end
    end
  end

  @doc """
  Volume-aware path resolution. Resolves `relative_path` against the named volume root.
  Returns `{:ok, abs_path}` or an error. Canonically equivalent filesystem spellings are
  resolved segment by segment; collisions return `{:error, :ambiguous_unicode_path}`.
  """
  def resolve_path(volume_name, relative_path) when is_binary(volume_name),
    do: resolve_path(volume_name, relative_path, [])

  def resolve_path(volume_name, relative_path, opts) when is_binary(volume_name) do
    volumes = list_volumes(opts)

    case Map.fetch(volumes, volume_name) do
      {:ok, vol_root} ->
        full = Path.expand(Path.join(vol_root, relative_path))

        if inside_path?(full, vol_root) do
          resolve_filesystem_spelling(vol_root, full)
        else
          {:error, :path_traversal}
        end

      :error ->
        {:error, :unknown_volume}
    end
  end

  defp resolve_path_against_base(relative_path, opts) do
    base = Path.expand(base_path(opts))
    full = Path.expand(Path.join(base, relative_path))

    if inside_path?(full, base) do
      resolve_filesystem_spelling(base, full)
    else
      {:error, :path_traversal}
    end
  end

  defp resolve_filesystem_spelling(root, full_path) do
    relative_path = Path.relative_to(full_path, root)

    if relative_path == "." do
      {:ok, Path.expand(root)}
    else
      resolve_filesystem_segments(Path.expand(root), Path.split(relative_path))
    end
  end

  defp resolve_filesystem_segments(current, []), do: {:ok, current}

  defp resolve_filesystem_segments(current, [segment | rest] = remaining) do
    case File.ls(current) do
      {:ok, entries} ->
        case SourcePath.equivalent_entry(segment, entries) do
          {:ok, exact_segment} ->
            resolve_filesystem_segments(Path.join(current, exact_segment), rest)

          :missing ->
            {:ok, Path.join([current | remaining])}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :enoent} ->
        {:ok, Path.join([current | remaining])}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Lists files and folders in the given directory relative to base path.
  Returns `{:ok, [%Zaq.Storage.FileExplorer.Entry{}]}`.
  """
  def list(relative_path \\ ".")

  def list(relative_path) do
    list(relative_path, [])
  end

  def list(relative_path, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(relative_path, opts),
         true <- File.dir?(full_path) do
      list_entries(full_path, nil, relative_path, opts)
    else
      false -> {:error, :not_a_directory}
      error -> error
    end
  end

  @doc """
  Volume-aware variant of `list/1`. Lists entries under `relative_path` within the named volume.
  """
  def list(volume_name, relative_path) when is_binary(volume_name),
    do: list(volume_name, relative_path, [])

  def list(volume_name, relative_path, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, relative_path, opts),
         true <- File.dir?(full_path) do
      list_entries(
        full_path,
        volume_name,
        Path.relative_to(full_path, mount.root_path),
        opts,
        mount
      )
    else
      false -> {:error, :not_a_directory}
      error -> error
    end
  end

  @doc """
  Returns metadata for a single file relative to base path.
  """
  def file_info(relative_path), do: file_info(relative_path, [])

  def file_info(relative_path, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(relative_path, opts),
         {:ok, stat} <- File.stat(full_path, time: :posix) do
      {:ok, Path.basename(full_path) |> build_entry(stat, nil, relative_path)}
    end
  end

  @doc """
  Volume-aware variant of `file_info/1`.
  """
  def file_info(volume_name, relative_path) when is_binary(volume_name),
    do: file_info(volume_name, relative_path, [])

  def file_info(volume_name, relative_path, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, relative_path, opts),
         {:ok, stat} <- File.stat(full_path, time: :posix) do
      Path.basename(full_path)
      |> build_entry(stat, volume_name, Path.relative_to(full_path, mount.root_path))
      |> attach_catalog(mount)
    end
  end

  @doc """
  Writes a file to the base path. Returns `{:ok, full_path}`.
  """
  def upload(filename, binary), do: upload(filename, binary, [])

  def upload(filename, binary, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(filename, opts),
         :ok <- full_path |> Path.dirname() |> File.mkdir_p(),
         :ok <- File.write(full_path, binary) do
      {:ok, full_path}
    end
  end

  @doc """
  Volume-aware variant of `upload/2`. Writes `binary` to `filename` within the named volume.
  """
  def upload(volume_name, filename, binary) when is_binary(volume_name) and is_binary(binary),
    do: upload(volume_name, filename, binary, [])

  def upload(volume_name, filename, binary, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, filename, opts),
         :ok <- full_path |> Path.dirname() |> File.mkdir_p(),
         :ok <- File.write(full_path, binary) do
      {:ok, display_path(volume_name, mount, full_path, opts)}
    end
  end

  @doc """
  Like `upload/2` but deduplicates the destination using OS-style suffixes.
  If `filename` already exists, writes to `stem(1).ext`, `stem(2).ext`, etc.
  Returns `{:ok, actual_full_path}`.
  """
  def upload_unique(filename, binary), do: upload_unique(filename, binary, [])

  def upload_unique(filename, binary, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(filename, opts),
         :ok <- full_path |> Path.dirname() |> File.mkdir_p() do
      unique = deduplicate_path(full_path)

      case File.write(unique, binary) do
        :ok -> {:ok, unique}
        error -> error
      end
    end
  end

  @doc """
  Volume-aware variant of `upload_unique/2`.
  """
  def upload_unique(volume_name, filename, binary)
      when is_binary(volume_name) and is_binary(binary),
      do: upload_unique(volume_name, filename, binary, [])

  def upload_unique(volume_name, filename, binary, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, filename, opts),
         :ok <- full_path |> Path.dirname() |> File.mkdir_p() do
      unique = deduplicate_path(full_path)

      case File.write(unique, binary) do
        :ok -> {:ok, display_path(volume_name, mount, unique, opts)}
        error -> error
      end
    end
  end

  defp display_path(volume, mount, physical_path, opts) do
    root = Map.fetch!(list_volumes(opts), volume)
    Path.join(root, Path.relative_to(physical_path, mount.root_path))
  end

  @doc """
  Deletes a single file relative to base path.
  """
  def delete(relative_path), do: delete(relative_path, [])

  def delete(relative_path, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(relative_path, opts) do
      File.rm(full_path)
    end
  end

  @doc """
  Volume-aware variant of `delete/1`.
  """
  def delete(volume_name, relative_path) when is_binary(volume_name),
    do: delete(volume_name, relative_path, [])

  def delete(volume_name, relative_path, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, relative_path, opts) do
      delete_mounted(mount, full_path, &File.rm/1)
    end
  end

  @doc """
  Recursively deletes a directory and all its contents relative to base path.
  """
  def delete_directory(relative_path), do: delete_directory(relative_path, [])

  def delete_directory(relative_path, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(relative_path, opts),
         true <- File.dir?(full_path) do
      File.rm_rf(full_path)
      :ok
    else
      false -> {:error, :not_a_directory}
      error -> error
    end
  end

  @doc """
  Volume-aware variant of `delete_directory/1`.
  """
  def delete_directory(volume_name, relative_path) when is_binary(volume_name),
    do: delete_directory(volume_name, relative_path, [])

  def delete_directory(volume_name, relative_path, opts) when is_binary(volume_name) do
    with {:ok, mount, full_path} <- resolve_mounted_path(volume_name, relative_path, opts),
         true <- File.dir?(full_path) do
      delete_mounted(mount, full_path, &File.rm_rf/1)
    else
      false -> {:error, :not_a_directory}
      error -> error
    end
  end

  defp delete_mounted(mount, full_path, delete) do
    Repo.transact(fn ->
      with :ok <- EntryCatalog.tombstone(mount, Path.relative_to(full_path, mount.root_path)) do
        full_path |> delete.() |> delete_result()
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp delete_result(:ok), do: {:ok, :ok}
  defp delete_result({:ok, _paths}), do: {:ok, :ok}
  defp delete_result({:error, reason, _path}), do: {:error, reason}
  defp delete_result(error), do: error

  @doc """
  Renames (moves) a file or directory. Both paths are relative to base path.
  """
  def rename(old_relative, new_relative), do: rename(old_relative, new_relative, [])

  def rename(old_relative, new_relative, opts) when is_list(opts) do
    with {:ok, old_full} <- resolve_path(old_relative, opts),
         {:ok, new_full} <- resolve_path(new_relative, opts) do
      File.rename(old_full, new_full)
    end
  end

  @doc """
  Volume-aware variant of `rename/2`. Both paths are relative to the named volume.
  """
  def rename(volume_name, old_relative, new_relative)
      when is_binary(volume_name) and is_binary(new_relative),
      do: rename(volume_name, old_relative, new_relative, [])

  def rename(volume_name, old_relative, new_relative, opts) when is_binary(volume_name) do
    with {:ok, mount, old_full} <- resolve_mounted_path(volume_name, old_relative, opts),
         {:ok, new_full} <- path_within_mount(mount, new_relative),
         :ok <- available_move_destination(old_full, new_full),
         {:ok, _entry} <- file_info(volume_name, old_relative, opts) do
      mounted_rename(mount, old_full, new_full)
    end
  end

  defp available_move_destination(path, path), do: :ok

  defp available_move_destination(_old_path, new_path) do
    case File.lstat(new_path) do
      {:error, :enoent} -> :ok
      {:ok, _stat} -> {:error, :catalog_conflict}
      error -> error
    end
  end

  defp mounted_rename(mount, old_full, new_full) do
    result =
      Repo.transaction(fn ->
        old_path = Path.relative_to(old_full, mount.root_path)
        new_path = Path.relative_to(new_full, mount.root_path)

        with {:ok, _entry} <- EntryCatalog.rename(mount, old_path, new_path),
             :ok <- File.rename(old_full, new_full) do
          :ok
        else
          {:error, %Ecto.Changeset{}} -> Repo.rollback(:catalog_conflict)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  @doc """
  Creates a directory (including parents) relative to base path.
  """
  def create_directory(relative_path), do: create_directory(relative_path, [])

  def create_directory(relative_path, opts) when is_list(opts) do
    with {:ok, full_path} <- resolve_path(relative_path, opts) do
      File.mkdir_p(full_path)
    end
  end

  @doc """
  Volume-aware variant of `create_directory/1`.
  """
  def create_directory(volume_name, relative_path) when is_binary(volume_name),
    do: create_directory(volume_name, relative_path, [])

  def create_directory(volume_name, relative_path, opts) when is_binary(volume_name) do
    with {:ok, _mount, full_path} <- resolve_mounted_path(volume_name, relative_path, opts) do
      File.mkdir_p(full_path)
    end
  end

  @doc """
  Returns the total size in bytes of all files recursively under the given folder.
  """
  def folder_size(volume_name, relative_path), do: folder_size(volume_name, relative_path, [])

  def folder_size(volume_name, relative_path, opts) do
    case resolve_path(volume_name, relative_path, opts) do
      {:ok, full_path} -> recursive_size(full_path)
      _ -> 0
    end
  end

  # ── Private helpers ──────────────────────────────────────────────

  defp deduplicate_path(path) do
    if File.exists?(path) do
      dir = Path.dirname(path)
      ext = Path.extname(path)
      stem = path |> Path.basename(ext) |> strip_suffix()
      find_free_path(dir, stem, ext, 1)
    else
      path
    end
  end

  defp strip_suffix(base), do: Regex.replace(~r/\(\d+\)$/, base, "")

  defp find_free_path(dir, stem, ext, n) do
    candidate = Path.join(dir, "#{stem}(#{n})#{ext}")
    if File.exists?(candidate), do: find_free_path(dir, stem, ext, n + 1), else: candidate
  end

  defp recursive_size(path) do
    case File.ls(path) do
      {:ok, names} -> Enum.reduce(names, 0, &(child_size(Path.join(path, &1)) + &2))
      _ -> 0
    end
  end

  defp child_size(child) do
    case File.stat(child) do
      {:ok, %{type: :directory}} -> recursive_size(child)
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  defp list_entries(full_path, volume_name, relative_path, opts, mount \\ nil) do
    full_path
    |> File.ls!()
    |> Enum.sort()
    |> Task.async_stream(
      fn name ->
        entry_path = listed_entry_path(full_path, name, mount)
        stat = File.stat!(entry_path, time: :posix)

        path =
          if mount,
            do: Path.relative_to(entry_path, mount.root_path),
            else: child_path(relative_path, name)

        build_entry(name, stat, volume_name, path)
      end,
      max_concurrency: file_stats_concurrency(opts),
      ordered: true,
      timeout: file_stats_timeout(opts)
    )
    |> Enum.flat_map(fn
      {:ok, entry} ->
        [entry]

      {:exit, reason} ->
        Logger.warning(
          "FileExplorer: skipped entry, stat timed out or crashed: #{inspect(reason)}"
        )

        []
    end)
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, entries} ->
      case attach_catalog(entry, mount) do
        {:ok, entry} -> {:cont, {:ok, [entry | entries]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp listed_entry_path(full_path, name, nil), do: Path.join(full_path, name)

  defp listed_entry_path(full_path, name, mount) do
    case path_within_mount(mount, Path.relative_to(Path.join(full_path, name), mount.root_path)) do
      {:ok, path} -> path
      {:error, reason} -> exit(reason)
    end
  end

  defp file_stats_concurrency(opts) do
    default = default_file_stats_concurrency()

    storage_config(opts)
    |> Keyword.get(:file_stats_concurrency, default)
    |> normalize_concurrency(default)
  end

  defp file_stats_timeout(opts) do
    storage_config(opts)
    |> Keyword.get(:file_stats_timeout, 10_000)
  end

  defp default_file_stats_concurrency do
    System.schedulers_online()
    |> Kernel.*(2)
    |> min(32)
    |> max(1)
  end

  defp normalize_concurrency(value, _default) when is_integer(value) and value > 0, do: value
  defp normalize_concurrency(_value, default), do: default

  defp inside_path?(path, root) do
    path = Path.expand(path)
    root = Path.expand(root)

    path == root or String.starts_with?(path, root <> "/")
  end

  # A file is named by its source, which is volume plus path and nothing else — no document
  # row is consulted, so a file that was never ingested is addressable exactly like one that
  # was.
  defp build_entry(name, stat, volume_name, relative_path) do
    normalized = SourcePath.normalize_relative(relative_path)
    source = source_for(volume_name, normalized)

    %Entry{
      id: source,
      name: name,
      type: if(stat.type == :directory, do: :directory, else: :file),
      size: stat.size,
      modified_at: stat.mtime |> DateTime.from_unix!(),
      volume: volume_name,
      relative_path: normalized,
      source: source
    }
  end

  defp attach_catalog(%Entry{volume: nil} = entry, nil), do: {:ok, entry}

  defp attach_catalog(%Entry{volume: volume, relative_path: path, type: type} = entry, mount) do
    case EntryCatalog.ensure(mount, volume, path, type) do
      {:ok, %EntryCatalog{} = catalog_entry} ->
        {:ok,
         %{entry | id: catalog_entry.id, parent_id: catalog_entry.parent_id, mount_id: mount.id}}

      {:error, :source_type_changed} = error ->
        error

      {:error, reason} ->
        {:error, {:catalog_unavailable, reason}}
    end
  end

  # Without a volume there is nothing to prefix — single-volume deployments store the bare
  # relative path.
  defp source_for(nil, relative_path), do: relative_path

  defp source_for(volume_name, relative_path),
    do: SourcePath.build_source(volume_name, relative_path)

  # Matches how the rest of ingestion joins a listing directory to an entry name — a "."
  # directory contributes nothing, so entries under the root are named bare.
  defp child_path(dir, name) when dir in [".", "", nil], do: name
  defp child_path(dir, name), do: Path.join(dir, name)

  defp storage_config(opts) do
    case Keyword.get(opts, :storage_config) do
      nil -> Config.get(:zaq, Zaq.Storage, [], opts)
      config -> config
    end
  end
end
