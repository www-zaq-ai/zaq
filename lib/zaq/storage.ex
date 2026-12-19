defmodule Zaq.Storage do
  @moduledoc """
  Storage role context for mounted-volume filesystem operations.

  This role owns bytes, directory metadata, volume mutation, and source-scoped
  access policy. Ingestion consumes records produced by storage-backed data
  sources, but it does not manage mounted files directly.
  """

  import Ecto.Query

  alias Zaq.Accounts.BOAuthorization
  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Identity.ActorNormalizer
  alias Zaq.Materialization.Handle
  alias Zaq.Permissions
  alias Zaq.Repo
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.FileExplorer
  alias Zaq.Storage.FileExplorer.Entry
  alias Zaq.Storage.Mount
  alias Zaq.Storage.MovePolicy
  alias Zaq.Storage.SourcePath
  alias Zaq.Storage.StorageEntry
  alias Zaq.Storage.VolumeConfig
  alias Zaq.Utils.Map, as: MapUtils

  @textual_mime_types ~w(
    application/json application/xml application/javascript
    application/yaml application/x-yaml application/x-sh
  )

  @doc "Returns configured storage volumes as `%{name => abs_path}`."
  def list_volumes(opts \\ []), do: file_explorer(opts).list_volumes(opts)

  @doc "Returns true when at least one volume is explicitly configured."
  def volumes_configured?(opts \\ []), do: file_explorer(opts).volumes_configured?(opts)

  @doc "Lists entries in a volume directory."
  def list_entries(volume_name, path, opts \\ []),
    do: file_explorer(opts).list(volume_name, path, opts)

  @doc "Returns metadata for one storage entry."
  def file_info(volume_name, path, opts \\ [])
  def file_info(nil, path, opts), do: file_explorer(opts).file_info(path, opts)

  def file_info(volume_name, path, opts),
    do: file_explorer(opts).file_info(volume_name, path, opts)

  @doc "Creates a directory in a volume."
  def create_directory(volume_name, path, opts \\ []),
    do: file_explorer(opts).create_directory(volume_name, path, opts)

  @doc "Writes a file without deduplicating the path."
  def save_file(volume_name, path, content, opts \\ []),
    do: file_explorer(opts).upload(volume_name, path, content, opts)

  @doc "Writes a file, deduplicating the path when a file already exists."
  def upload_file(volume_name, path, content, opts \\ []),
    do: file_explorer(opts).upload_unique(volume_name, path, content, opts)

  @doc "Deletes a file."
  def delete_file(volume_name, path, opts \\ []),
    do: file_explorer(opts).delete(volume_name, path, opts)

  @doc "Deletes a directory recursively."
  def delete_directory(volume_name, path, opts \\ []),
    do: file_explorer(opts).delete_directory(volume_name, path, opts)

  @doc "Renames or moves a storage entry inside one volume."
  def rename_entry(volume_name, old_path, new_path, opts \\ []) do
    Repo.transact(fn ->
      with {:ok, mount, opts} <- lock_move_mount(volume_name, opts) do
        rename_mounted_entry(mount, volume_name, old_path, new_path, opts)
      end
    end)
    |> case do
      {:ok, result} -> result
      error -> error
    end
  end

  defp rename_result(:ok), do: {:ok, :ok}
  defp rename_result({:ok, _} = result), do: {:ok, result}
  defp rename_result(error), do: error

  defp lock_move_mount(volume, opts) do
    with {:ok, mount, _root} <- FileExplorer.resolve_mounted_path(volume, ".", opts),
         :ok <- lock_move_mount_row(mount) do
      {:ok, mount, Keyword.put(opts, :expected_mount_id, mount.id)}
    end
  end

  defp lock_move_mount_row(%Mount{id: id}) do
    case Repo.one(from m in Mount, where: m.id == ^id, select: m.id, lock: "FOR UPDATE") do
      ^id -> :ok
      nil -> {:error, :not_found}
    end
  end

  defp rename_mounted_entry(mount, volume, old_path, new_path, opts) do
    with {:ok, old_path} <- physical_move_path(volume, old_path, opts),
         {:ok, new_path} <- physical_move_path(volume, new_path, opts),
         :ok <- authorize_policy_move(mount, volume, old_path, new_path, opts) do
      file_explorer(opts).rename(volume, old_path, new_path, opts)
      |> rename_result()
    end
  end

  defp physical_move_path(volume, path, opts) do
    with {:ok, mount, full_path} <- FileExplorer.resolve_mounted_path(volume, path, opts) do
      {:ok, Path.relative_to(full_path, mount.root_path)}
    end
  end

  defp authorize_policy_move(mount, volume, old_path, new_path, opts) do
    destination_path = Path.dirname(new_path)

    if Path.dirname(old_path) == destination_path,
      do: :ok,
      else: verify_move_policy(mount, volume, old_path, destination_path, opts)
  end

  defp verify_move_policy(mount, volume, old_path, destination_path, opts) do
    with {:ok, source} <- file_info(volume, old_path, opts),
         {:ok, %Entry{type: type} = destination} when type in [:directory, "directory"] <-
           file_info(volume, destination_path, opts),
         {:ok, changes?} <- MovePolicy.changes?(mount, source, destination) do
      authorize_changed_policy(changes?, source, destination, opts)
    else
      {:ok, _} -> {:error, :enotdir}
      error -> error
    end
  end

  defp authorize_changed_policy(false, _source, _destination, _opts), do: :ok

  defp authorize_changed_policy(true, source, destination, opts) do
    with :ok <- authorize_entry(source, :update, opts),
         :ok <- authorize_entry(destination, :write, opts),
         {:ok, _user} <- BOAuthorization.authorize(opts[:actor], :edit_resource_policies) do
      :ok
    end
  end

  @doc "Resolves a volume-relative path to an absolute path."
  def resolve_path(volume_name, path, opts \\ []),
    do: file_explorer(opts).resolve_path(volume_name, path, opts)

  @doc "Returns the storage entry for a source locator."
  @spec describe_document(String.t()) :: {:ok, Entry.t()} | {:error, term()}
  def describe_document(source, opts \\ []) do
    with {:ok, opts} <- disk_config_opts(%{}, opts) do
      entry_from_source(source, opts)
    end
  end

  @doc """
  Returns current, complete source ancestry for a mount-bound catalog UUID.

  Verifies configured physical ownership, active canonical filesystem identity and
  the strict catalog graph before ordinary source-read authorization. No mount or
  catalog row is registered or repaired. Paths are not accepted as identity, and
  source ACL bypass cannot bypass structural/root verification. The revision is a
  snapshot of parent edges, not a permanent freshness or policy-authorization grant.
  """
  @spec source_ancestry(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def source_ancestry(file_id, opts \\ []) do
    with {:ok, id} <- source_uuid(file_id),
         {:ok, opts} <- disk_config_opts(%{}, opts),
         %EntryCatalog{mount_id: mount_id} = catalog when not is_nil(mount_id) <-
           entry_catalog(opts).by_id(id),
         %Mount{} = mount <- Repo.get(Mount, mount_id),
         {:ok, volume} <- source_volume(catalog, mount, opts),
         {:ok, graph} <- entry_catalog(opts).verified_ancestry(mount, id),
         :ok <- verify_source_path(catalog, mount, volume, opts),
         entry = source_entry(catalog, graph, volume),
         :ok <- authorize_entry(entry, :read, opts) do
      {:ok,
       %{
         entry: entry,
         resource: {"storage_entry", id},
         ancestors: Enum.map(graph.ancestor_ids, &{"storage_entry", &1}),
         parent_revision: graph.parent_revision
       }}
    else
      nil -> {:error, :not_found}
      %EntryCatalog{} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp source_uuid(id) do
    if match?({:ok, ^id}, Ecto.UUID.cast(id)),
      do: {:ok, id},
      else: {:error, :invalid_source_identity}
  end

  defp source_volume(catalog, mount, opts) do
    file_explorer(opts).list_volumes(opts)
    |> Map.keys()
    |> Enum.sort_by(&{&1 != catalog.volume, &1})
    |> Enum.find_value(fn volume ->
      case file_explorer(opts).resolve_root(volume, opts) do
        {:ok, root} when root == mount.root_path -> {:ok, volume}
        _unverified_root -> nil
      end
    end)
    |> case do
      nil -> {:error, :not_found}
      owner -> owner
    end
  end

  defp verify_source_path(catalog, mount, volume, opts) do
    expected_kind = if catalog.kind == "directory", do: :directory, else: :file

    case file_explorer(opts).inspect_root_path(volume, catalog.relative_path, opts) do
      {:ok, %{root_path: root, relative_path: path, kind: kind}}
      when root == mount.root_path and path == catalog.relative_path and kind == expected_kind ->
        :ok

      _unverified_path ->
        {:error, :not_found}
    end
  end

  defp source_entry(catalog, graph, volume) do
    %Entry{
      id: catalog.id,
      mount_id: catalog.mount_id,
      parent_id: graph.parent_id,
      parent_revision: graph.parent_revision,
      ancestor_ids: graph.ancestor_ids,
      name:
        if(catalog.relative_path == ".", do: volume, else: Path.basename(catalog.relative_path)),
      type: if(catalog.kind == "directory", do: :directory, else: :file),
      volume: volume,
      relative_path: catalog.relative_path,
      source: SourcePath.build_source(volume, catalog.relative_path)
    }
  end

  @doc "Returns storage entries as a page-shaped map consumed by DiskBridge."
  @spec list_documents(map()) :: {:ok, map()} | {:error, term()}
  def list_documents(params \\ %{}, opts \\ []) when is_map(params) do
    with {:ok, opts} <- disk_config_opts(params, opts) do
      cond do
        parent = parent_source(params) ->
          list_directory_entries(split_parent(parent, opts), params, opts)

        root_path?(params) ->
          list_all_volume_entries(params, opts)

        true ->
          list_volume_roots(params, opts)
      end
    end
  end

  @doc "Writes a new storage file and returns its entry."
  @spec persist_document(map()) :: {:ok, map()} | {:error, term()}
  def persist_document(request, opts \\ []) when is_map(request) do
    with {:ok, opts} <- disk_config_opts(request, opts),
         {:ok, {volume_name, dir}} <- destination(request, opts),
         :ok <- authorize_create_in_parent(volume_name, dir, opts),
         {:ok, name} <- required(request, "name", :name_required),
         {:ok, content} <- decode_content(request),
         dest = dir |> Path.join(name) |> SourcePath.normalize_relative(),
         {:ok, _absolute_path} <- upload_file(volume_name, dest, content, opts),
         {:ok, entry} <- file_info(volume_name, dest, opts) do
      {:ok, %{status: "created", entry: entry}}
    end
  end

  @doc "Creates a storage directory and returns its entry."
  @spec persist_directory(map()) :: {:ok, map()} | {:error, term()}
  def persist_directory(request, opts \\ []) when is_map(request) do
    with {:ok, opts} <- disk_config_opts(request, opts),
         {:ok, {volume_name, dir}} <- destination(request, opts),
         :ok <- authorize_create_in_parent(volume_name, dir, opts),
         {:ok, name} <- required(request, "name", :name_required),
         dest = dir |> Path.join(name) |> SourcePath.normalize_relative(),
         :ok <- create_directory(volume_name, dest, opts),
         {:ok, entry} <- file_info(volume_name, dest, opts) do
      {:ok, %{status: "created", entry: entry}}
    end
  end

  @doc "Reads an authorized storage file's bytes, encoding, filename, and MIME type."
  @spec materialize_document(map()) :: {:ok, map()} | {:error, term()}
  def materialize_document(request, opts \\ []) when is_map(request) do
    with {:ok, opts} <- disk_config_opts(request, opts),
         {:ok, source} <- required(request, "file_id", :file_id_required) do
      materialize_source(source, request, opts)
    end
  end

  @doc "Updates content, name, or parent directory for a storage file."
  @spec update_document(map()) :: {:ok, map()} | {:error, term()}
  def update_document(request, opts \\ []) when is_map(request) do
    with {:ok, {volume_name, target, content, opts}} <-
           Repo.transact(fn -> prepare_document_update(request, opts) end),
         :ok <- write_content(volume_name, target, content, opts),
         {:ok, entry} <- file_info(volume_name, target, opts) do
      {:ok, %{status: "updated", entry: entry}}
    end
  end

  defp prepare_document_update(request, opts) do
    with {:ok, opts} <- disk_config_opts(request, opts),
         {:ok, file_id} <- required(request, "file_id", :file_id_required),
         {:ok, {volume_name, _path}} <- resolve_entry_ref(file_id, opts),
         {:ok, mount, opts} <- lock_move_mount(volume_name, opts),
         {:ok, %Entry{relative_path: path} = current_entry} <- entry_for_ref(file_id, opts),
         :ok <- authorize_entry(current_entry, :update, opts),
         {:ok, target} <- move_target(volume_name, path, request, opts),
         {:ok, target} <- physical_move_path(volume_name, target, opts),
         :ok <- authorize_move_destination(volume_name, path, target, opts),
         {:ok, content} <- prepare_content(request),
         :ok <- move(mount, volume_name, path, target, opts) do
      {:ok, {volume_name, target, content, opts}}
    end
  end

  @doc "Deletes the storage entry named by source."
  @spec delete_document(String.t() | map()) :: {:ok, map()} | {:error, term()}
  def delete_document(file_id_or_request, opts \\ [])

  def delete_document(%{} = request, opts) do
    with {:ok, opts} <- disk_config_opts(request, opts),
         {:ok, file_id} <- required(request, "file_id", :file_id_required) do
      delete_document(file_id, opts)
    end
  end

  def delete_document(file_id, opts) when is_binary(file_id) do
    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, %Entry{type: type, volume: volume_name, relative_path: path} = entry} <-
           entry_for_ref(file_id, opts),
         opts = Keyword.put(opts, :expected_mount_id, entry.mount_id),
         :ok <- authorize_entry(entry, :delete, opts),
         :ok <- delete_entry(volume_name, path, type, opts) do
      {:ok, %{status: "deleted"}}
    end
  end

  @doc "Lists source-scoped grants for a storage entry."
  @spec list_document_grants(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_document_grants(file_id, opts \\ []) when is_binary(file_id) do
    permissions = permissions(opts)

    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, entry} <- permission_entry(file_id, opts) do
      ancestors = entry_ancestor_resources(entry.id, opts)

      grants =
        entry.id
        |> storage_resource()
        |> permissions.list_effective(Keyword.put(opts, :ancestors, ancestors))
        |> Enum.map(&permission_grant(&1, opts))

      {:ok,
       %{
         effective_permissions: grants
       }}
    end
  end

  @doc "Grants source-scoped access to a storage entry."
  @spec grant_document_access(String.t(), map()) :: {:ok, term()} | {:error, term()}
  def grant_document_access(file_id, attrs, opts \\ [])
      when is_binary(file_id) and is_map(attrs) do
    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, entry} <- permission_entry(file_id, opts) do
      entry.id |> storage_resource() |> permissions(opts).grant(attrs)
    end
  end

  @doc "Replaces direct source-scoped grants for a storage entry."
  @spec replace_document_grants(String.t(), [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def replace_document_grants(file_id, grants, opts \\ [])
      when is_binary(file_id) and is_list(grants) do
    catalog = entry_catalog(opts)

    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, entry} <- permission_entry(file_id, opts),
         :ok <- authorize_manage_entry(entry, opts),
         {:ok, _direct} <-
           permissions(opts).replace(
             storage_resource(entry.id),
             normalize_grants(grants, opts),
             opts
           ) do
      affected_ids = [entry.id | Enum.map(catalog.descendants(entry.id), & &1.id)]
      {:ok, %{status: "updated", file_id: entry.id, affected_file_ids: affected_ids}}
    end
  end

  @doc """
  Incrementally upserts and revokes direct source grants for a file or folder.

  Unmentioned direct grants and all inherited grants are preserved. The source
  mutation is transactional; indexed-document projection synchronization is
  coordinated by `Zaq.Ingestion` after this operation succeeds.
  """
  def update_document_grants(file_id, grants, revocations, opts \\ [])
      when is_binary(file_id) and is_list(grants) and is_list(revocations) do
    catalog = entry_catalog(opts)

    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, entry} <- permission_entry(file_id, opts),
         :ok <- authorize_manage_entry(entry, opts),
         {:ok, normalized_grants, normalized_revocations} <-
           normalize_permission_changes(grants, revocations, opts),
         {:ok, _direct} <-
           permissions(opts).mutate(
             storage_resource(entry.id),
             normalized_grants,
             normalized_revocations,
             opts
           ) do
      affected_ids = [entry.id | Enum.map(catalog.descendants(entry.id), & &1.id)]
      {:ok, %{status: "updated", file_id: entry.id, affected_file_ids: affected_ids}}
    end
  end

  @doc """
  Searches readable storage entries recursively by filename.

  An optional `path` scopes the search to a volume (`volume`), a directory
  (`volume/folder`), or a catalog directory id. Without a path, or with `/`
  or `.`, searches all mounted volumes. An unresolved scope never falls back
  to searching the whole datasource.
  """
  @spec search_documents(map()) :: {:ok, map()} | {:error, term()}
  def search_documents(params, opts \\ []) when is_map(params) do
    with {:ok, opts} <- disk_config_opts(params, opts),
         {:ok, query} <- required(params, "query", :query_required),
         {:ok, roots} <- search_roots(MapUtils.present_value(params, "path"), opts) do
      query = String.downcase(query)

      entries =
        Enum.flat_map(roots, fn {volume, path} -> search_volume(volume, path, query, opts) end)

      permission_data = listing_permission_data(entries, false, opts)

      entries =
        entries
        |> Enum.filter(&can_read_entry?(&1, permission_data, opts))
        |> Enum.take(100)

      {:ok, entry_page(entries, length(entries))}
    end
  end

  @doc "Reports mounted storage volume counts."
  @spec volume_stats() :: {:ok, map()}
  def volume_stats(opts \\ []) do
    with {:ok, opts} <- disk_config_opts(%{}, opts),
         {:ok, root_volumes} <- existing_volume_roots(opts),
         {:ok, roots} <- catalog_roots(root_volumes, opts) do
      volumes = list_volumes(opts)

      entries =
        Enum.flat_map(volumes, fn {volume, _root} -> search_volume(volume, ".", "", opts) end)

      principal_resources = principal_count_resources(Enum.map(roots, &elem(&1, 1)), entries)

      {:ok,
       %{
         files_count: Enum.count(entries, &(&1.type == :file)),
         folders_count: Enum.count(entries, &(&1.type == :directory)),
         principals_count: permissions(opts).count_principals(principal_resources),
         root_folders: volumes |> Map.keys() |> Enum.sort()
       }}
    end
  end

  defp principal_count_resources(root_resources, entries) do
    (root_resources ++ entries)
    |> Enum.flat_map(fn
      %{id: id, parent_id: parent_id} -> [id, parent_id]
      %{id: id} -> [id]
      _entry -> []
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.map(&storage_resource/1)
  end

  defp list_volume_roots(params, opts) do
    with {:ok, volumes} <- existing_volume_roots(opts),
         {:ok, roots} <- catalog_roots(volumes, opts) do
      stats = Map.new(volumes)

      entries =
        Enum.map(roots, fn {volume, catalog_entry} ->
          stat = Map.fetch!(stats, volume)

          %Entry{
            id: catalog_entry.id,
            parent_id: catalog_entry.parent_id,
            mount_id: catalog_entry.mount_id,
            name: volume,
            type: :directory,
            size: stat.size,
            modified_at: stat.mtime |> DateTime.from_unix!(),
            volume: volume,
            relative_path: ".",
            source: volume
          }
        end)

      entries
      |> Enum.sort_by(& &1.name)
      |> paginate_entries(nil, ".", params, opts)
    end
  end

  defp list_all_volume_entries(params, opts) do
    with {:ok, volumes} <- existing_volume_roots(opts),
         {:ok, entries} <- list_volume_entries(volumes, opts) do
      paginate_entries(entries, nil, "/", params, opts)
    end
  end

  defp existing_volume_roots(opts) do
    list_volumes(opts)
    |> Enum.reduce_while({:ok, []}, fn {volume, root}, {:ok, volumes} ->
      case File.stat(root, time: :posix) do
        {:ok, %{type: :directory} = stat} ->
          {:cont, {:ok, [{volume, stat} | volumes]}}

        {:ok, _stat} ->
          {:halt, {:error, {:volume_unavailable, volume, :not_a_directory}}}

        {:error, :enoent} ->
          {:cont, {:ok, volumes}}

        {:error, reason} ->
          {:halt, {:error, {:volume_unavailable, volume, reason}}}
      end
    end)
  end

  defp list_volume_entries(volumes, opts) do
    Enum.reduce_while(volumes, {:ok, []}, fn {volume, _stat}, {:ok, entries} ->
      case list_entries(volume, ".", opts) do
        {:ok, volume_entries} ->
          {:cont, {:ok, volume_entries ++ entries}}

        {:error, reason} ->
          {:halt, {:error, {:volume_unavailable, volume, reason}}}
      end
    end)
  end

  defp catalog_volume_root(volume, opts) do
    with {:ok, mount} <- FileExplorer.resolve_mount(volume, opts),
         {:ok, entry} <- entry_catalog(opts).ensure(mount, volume, ".", :directory) do
      entry
    else
      {:error, reason} -> {:error, {:catalog_unavailable, reason}}
    end
  end

  defp catalog_roots(volumes, opts) do
    Enum.reduce_while(volumes, {:ok, []}, fn {volume, _root}, {:ok, entries} ->
      case catalog_volume_root(volume, opts) do
        %EntryCatalog{} = entry -> {:cont, {:ok, [{volume, entry} | entries]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp list_directory_entries({nil, _path}, _params, _opts), do: {:error, :volume_required}
  defp list_directory_entries({:error, reason}, _params, _opts), do: {:error, reason}

  defp list_directory_entries({volume_name, path}, params, opts) do
    with {:ok, entries} <- list_entries(volume_name, path, opts) do
      paginate_entries(entries, volume_name, path, params, opts)
    end
  end

  defp entry_page(entries, scanned), do: %{entries: entries, scanned: scanned}

  defp entry_page(entries, scanned, pagination),
    do: %{entries: entries, scanned: scanned, pagination: pagination}

  defp paginate_entries(entries, volume_name, path, params, opts) do
    with {:ok, page_size} <- page_size(params),
         {:ok, last_source} <- cursor_source(params, volume_name, path) do
      include_permissions? = MapUtils.present_value(params, "include_permissions") == true
      permission_data = listing_permission_data(entries, include_permissions?, opts)

      ordered =
        entries
        |> filter_list_kind(params)
        |> Enum.filter(&can_read_entry?(&1, permission_data, opts))
        |> Enum.sort_by(& &1.source)

      filtered =
        if last_source, do: Enum.filter(ordered, &(&1.source > last_source)), else: ordered

      page_entries = Enum.take(filtered, page_size + 1)
      returned = Enum.take(page_entries, page_size)
      has_more? = length(page_entries) > page_size

      cursor =
        if has_more? do
          returned
          |> List.last()
          |> then(&issue_cursor(volume_name, path, &1.source))
        end

      page =
        entry_page(returned, length(entries), %{
          cursor: cursor,
          has_more?: has_more?,
          page_size: page_size,
          pages_loaded: nil,
          truncated?: false
        })

      permission_data =
        maybe_load_returned_permissions(permission_data, returned, include_permissions?, opts)

      {:ok, maybe_put_permissions(page, permission_data, include_permissions?, opts)}
    end
  end

  defp filter_list_kind(entries, params) do
    filters = MapUtils.present_value(params, "filters") || %{}

    case MapUtils.present_value(filters, "kind") do
      "folder" -> Enum.filter(entries, &(&1.type == :directory))
      _ -> entries
    end
  end

  defp maybe_put_permissions(%{entries: entries} = page, permission_data, true, opts) do
    opts =
      Keyword.put_new_lazy(opts, :everyone_team_id, fn -> permissions(opts).everyone_team_id() end)

    Map.put(
      page,
      :permissions_by_id,
      Map.new(entries, &{&1.id, permissions_for_entry(&1, permission_data, opts)})
    )
  end

  defp maybe_put_permissions(page, _permission_data, _include_permissions?, _opts), do: page

  defp listing_permission_data(entries, include_permissions?, opts) do
    entries_with_ids = Enum.filter(entries, &mounted_entry?/1)

    if Keyword.get(opts, :skip_permissions, false) do
      %{ancestors_by_id: %{}, grants_by_id: %{}}
    else
      ancestors_by_id = entry_ancestor_resources_many(entries_with_ids, opts)
      access = permissions(opts).access(person_from_opts(opts), :read)

      effective_opts = if include_permissions?, do: opts, else: Keyword.put(opts, :access, access)
      grants_by_id = effective_grants_by_id(entries_with_ids, ancestors_by_id, effective_opts)

      %{
        access: access,
        ancestors_by_id: ancestors_by_id,
        grants_by_id: grants_by_id,
        display_grants_by_id: grants_by_id
      }
    end
  end

  defp maybe_load_returned_permissions(
         %{display_grants_by_id: _} = data,
         _entries,
         _include?,
         _opts
       ),
       do: data

  defp maybe_load_returned_permissions(data, entries, true, opts) do
    entries_with_ids = Enum.filter(entries, &is_binary(&1.id))
    ancestors_by_id = ensure_ancestors_by_id(data.ancestors_by_id, entries_with_ids, opts)

    Map.put(
      data,
      :display_grants_by_id,
      effective_grants_by_id(entries_with_ids, ancestors_by_id, opts)
    )
    |> Map.put(:ancestors_by_id, ancestors_by_id)
  end

  defp maybe_load_returned_permissions(data, _entries, _include?, _opts), do: data

  defp ensure_ancestors_by_id(ancestors_by_id, entries, opts) when map_size(ancestors_by_id) == 0,
    do: entry_ancestor_resources_many(entries, opts)

  defp ensure_ancestors_by_id(ancestors_by_id, _entries, _opts), do: ancestors_by_id

  defp permissions_for_entry(%Entry{id: id}, %{display_grants_by_id: grants_by_id}, opts)
       when is_binary(id) do
    grants_by_id
    |> Map.get(id, [])
    |> Enum.map(&entry_permission_grant(&1, opts))
  end

  defp permissions_for_entry(%Entry{id: id}, %{grants_by_id: grants_by_id}, opts)
       when is_binary(id) do
    grants_by_id
    |> Map.get(id, [])
    |> Enum.map(&entry_permission_grant(&1, opts))
  end

  defp permissions_for_entry(_entry, _permission_data, _opts), do: []

  defp effective_grants_by_id([], _ancestors_by_id, _opts), do: %{}

  defp effective_grants_by_id(entries, ancestors_by_id, opts) do
    chains =
      Enum.map(entries, fn %Entry{id: id} ->
        {storage_resource(id), Map.get(ancestors_by_id, id, [])}
      end)

    permissions = permissions(opts)

    results =
      if function_exported?(permissions, :list_effective_many, 2) do
        permissions.list_effective_many(chains, opts)
      else
        Enum.map(chains, fn {resource, ancestors} ->
          {resource,
           permissions.list_effective(resource, Keyword.put(opts, :ancestors, ancestors))}
        end)
      end

    Map.new(results, fn {%StorageEntry{id: id}, grants} -> {id, grants} end)
  end

  defp entry_ancestor_resources_many(entries, opts) do
    ids = Enum.map(entries, & &1.id)
    catalog = entry_catalog(opts)

    ancestors_by_id =
      if function_exported?(catalog, :ancestors_many, 1) do
        catalog.ancestors_many(ids)
      else
        Map.new(ids, &{&1, catalog.ancestors(&1)})
      end

    Map.new(ids, fn id ->
      ancestors = ancestors_by_id |> Map.get(id, []) |> Enum.map(&storage_resource(&1.id))
      {id, ancestors}
    end)
  end

  defp page_size(params) do
    raw = MapUtils.present_value(params, "page_size") || 100

    case raw do
      value when is_integer(value) and value > 0 -> {:ok, min(value, 500)}
      value when is_binary(value) -> parse_page_size(value)
      _ -> {:error, :invalid_page_size}
    end
  end

  defp parse_page_size(value) do
    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> {:ok, min(integer, 500)}
      _ -> {:error, :invalid_page_size}
    end
  end

  defp cursor_source(params, volume_name, path) do
    case MapUtils.present_value(params, "page_token") do
      nil ->
        {:ok, nil}

      token ->
        with {:ok, %{type: "storage_page_cursor", locator: locator}} <- Handle.verify(token),
             true <-
               Map.get(locator, "volume") == volume_name || {:error, :cursor_context_mismatch},
             true <- Map.get(locator, "path") == path || {:error, :cursor_context_mismatch},
             source when is_binary(source) <- Map.get(locator, "source") do
          {:ok, source}
        else
          {:ok, _other} -> {:error, :invalid_page_token}
          {:error, reason} -> {:error, reason}
          _ -> {:error, :invalid_page_token}
        end
    end
  end

  defp issue_cursor(volume_name, path, source) do
    {:ok, token} =
      Handle.issue("storage_page_cursor", %{
        "volume" => volume_name,
        "path" => path,
        "source" => source
      })

    token
  end

  defp entry_from_source(source, opts) do
    with {:ok, %Entry{} = entry} <- entry_for_ref(source, opts),
         :ok <- authorize_entry(entry, :read, opts) do
      {:ok, entry}
    end
  end

  defp materialize_source(source, request, opts) do
    with {:ok, %Entry{} = entry} <- entry_for_ref(source, opts),
         :ok <- authorize_entry(entry, :read, opts),
         {:ok, absolute_path} <- FileExplorer.resolve_entry_path(entry, opts),
         {:ok, binary} <-
           read_document(
             absolute_path,
             MapUtils.present_value(request, :materialization_max_bytes)
           ) do
      {:ok, content_answer(entry, binary, request, opts)}
    end
  end

  defp read_document(path, nil), do: File.read(path)

  defp read_document(path, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    case File.open(path, [:read, :binary, :raw], &:file.read(&1, max_bytes + 1)) do
      {:ok, {:ok, bytes}} when byte_size(bytes) <= max_bytes -> {:ok, bytes}
      {:ok, {:ok, _bytes}} -> {:error, :file_too_large}
      {:ok, :eof} -> {:ok, <<>>}
      {:ok, {:error, _reason} = error} -> error
      {:error, _reason} = error -> error
    end
  end

  defp read_document(_path, _max_bytes), do: {:error, :invalid_materialization_limit}

  defp disk_config_opts(request, opts) do
    cond do
      Keyword.has_key?(opts, :storage_config) ->
        {:ok, opts}

      config_id = disk_config_id(request, opts) ->
        with {:ok, config} <- fetch_enabled_disk_config(config_id),
             {:ok, storage_opts} <- VolumeConfig.opts_for_channel_config(config, opts) do
          {:ok, Keyword.merge(opts, storage_opts)}
        end

      true ->
        default_disk_config_opts(opts)
    end
  end

  defp default_disk_config_opts(opts) do
    case fetch_single_enabled_disk_config() do
      {:ok, config} ->
        with {:ok, storage_opts} <- VolumeConfig.opts_for_channel_config(config, opts) do
          {:ok, Keyword.merge(opts, storage_opts)}
        end

      {:error, :disk_channel_config_not_found} = error ->
        if volumes_configured?(opts), do: {:ok, opts}, else: error

      error ->
        error
    end
  end

  defp fetch_enabled_disk_config(config_id) do
    with {:ok, id} <- parse_config_id(config_id),
         %ChannelConfig{provider: "disk", kind: "data_source", enabled: true} = config <-
           Repo.get(ChannelConfig, id) do
      {:ok, config}
    else
      _ -> {:error, :disk_channel_config_not_found}
    end
  end

  defp disk_config_id(request, opts) do
    MapUtils.present_value(request, "config_id") || Keyword.get(opts, :config_id)
  end

  defp fetch_single_enabled_disk_config do
    case ChannelConfig.list_enabled_by_kind(:data_source, ["disk"]) do
      [config] -> {:ok, config}
      [] -> {:error, :disk_channel_config_not_found}
      _configs -> {:error, :ambiguous_disk_channel_config}
    end
  end

  defp parse_config_id(id) when is_integer(id), do: {:ok, id}

  defp parse_config_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, :invalid_disk_channel_config_id}
    end
  end

  defp parse_config_id(_id), do: {:error, :invalid_disk_channel_config_id}

  defp resolve_entry_ref(ref, opts) when is_binary(ref) do
    if dashed_uuid?(ref) do
      with {:ok, uuid} <- Ecto.UUID.cast(ref),
           %EntryCatalog{mount_id: mount_id} = entry when not is_nil(mount_id) <-
             entry_catalog(opts).by_id(uuid) do
        volume_for_entry(entry, opts)
      else
        _ -> {:error, :not_found}
      end
    else
      {:ok, SourcePath.split_source(ref, nil, nil, opts)}
    end
  end

  defp volume_for_entry(entry, opts) do
    list_volumes(opts)
    |> Enum.sort_by(fn {volume, _root} -> volume != entry.volume end)
    |> Enum.reduce_while({:error, :not_found}, fn {volume, _root}, error ->
      case FileExplorer.resolve_mount(volume, opts) do
        {:ok, %{id: id}} when id == entry.mount_id ->
          {:halt, {:ok, {volume, entry.relative_path}}}

        _ ->
          {:cont, error}
      end
    end)
  end

  defp entry_for_ref(ref, opts) do
    with {:ok, {volume, path}} <- resolve_entry_ref(ref, opts),
         {:ok, %Entry{} = entry} <- file_info(volume, path, opts) do
      cond do
        not mounted_entry?(entry) -> {:error, :unauthorized}
        dashed_uuid?(ref) and ref != entry.id -> {:error, :not_found}
        true -> {:ok, entry}
      end
    end
  end

  defp permission_entry(id, opts) do
    if dashed_uuid?(id), do: entry_for_ref(id, opts), else: {:error, :not_found}
  end

  defp dashed_uuid?(ref) when is_binary(ref),
    do:
      String.match?(
        ref,
        ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/
      )

  defp dashed_uuid?(_ref), do: false

  defp content_answer(%Entry{} = entry, binary, request, opts) do
    mime_type = mime(opts).from_path(entry.name)

    {content, encoding} =
      if base64?(mime_type, binary, request) do
        {Base.encode64(binary), "base64"}
      else
        {binary, nil}
      end

    %{content: content, encoding: encoding, name: entry.name, mime_type: mime_type}
  end

  defp base64?(mime_type, binary, request) do
    MapUtils.present_value(request, "encoding") == "base64" or
      not (textual_mime?(mime_type) and String.valid?(binary))
  end

  defp textual_mime?(mime) when is_binary(mime),
    do: String.starts_with?(mime, "text/") or mime in @textual_mime_types

  defp textual_mime?(_), do: false

  defp prepare_content(request) do
    case MapUtils.present_value(request, "content") do
      nil ->
        {:ok, :unchanged}

      _content ->
        decode_content(request)
    end
  end

  defp write_content(_volume, _path, :unchanged, _opts), do: :ok

  defp write_content(volume, path, content, opts) do
    with {:ok, _absolute_path} <- save_file(volume, path, content, opts) do
      :ok
    end
  end

  defp move_target(volume_name, path, request, opts) do
    name = MapUtils.present_value(request, "name") || Path.basename(path)

    case MapUtils.present_value(request, "parent_id") do
      nil -> move_target_for_path(volume_name, path, name, request, opts)
      parent_id -> move_target_for_parent(volume_name, path, name, parent_id, opts)
    end
  end

  defp move_target_for_parent(volume_name, path, name, parent_id, opts) do
    with {:ok, dir} <- move_parent_directory(volume_name, parent_id, opts),
         {:ok, %Entry{type: type}} when type in [:directory, "directory"] <-
           file_info(volume_name, dir, opts) do
      target = dir |> Path.join(name) |> SourcePath.normalize_relative()
      if target == path, do: {:error, :already_in_destination}, else: {:ok, target}
    else
      {:ok, _} -> {:error, :not_a_directory}
      error -> error
    end
  end

  defp move_parent_directory(volume, volume, _opts), do: {:ok, "."}

  defp move_parent_directory(volume, parent_id, opts) do
    cond do
      dashed_uuid?(parent_id) ->
        with {:ok, {owner_volume, dir}} <- resolve_entry_ref(parent_id, opts),
             {:ok, owner} <- FileExplorer.resolve_mount(owner_volume, opts),
             {:ok, target} <- FileExplorer.resolve_mount(volume, opts),
             true <- owner.id == target.id || {:error, :cross_volume_move_unsupported} do
          {:ok, dir}
        end

      Map.has_key?(list_volumes(opts), parent_id) ->
        {:error, :cross_volume_move_unsupported}

      true ->
        {:error, :not_found}
    end
  end

  defp move_target_for_path(volume_name, path, name, request, opts) do
    case MapUtils.present_value(request, "path") do
      nil ->
        {:ok, path |> Path.dirname() |> Path.join(name) |> SourcePath.normalize_relative()}

      new_path ->
        case split_parent(new_path, opts) do
          {:error, reason} -> {:error, reason}
          {^volume_name, dir} -> {:ok, dir |> Path.join(name) |> SourcePath.normalize_relative()}
          {nil, dir} -> {:ok, dir |> Path.join(name) |> SourcePath.normalize_relative()}
          {_other_volume, _dir} -> {:error, :cross_volume_move_unsupported}
        end
    end
  end

  defp move(_mount, _volume, path, path, _opts), do: :ok

  defp move(mount, volume, path, target, opts) do
    case rename_mounted_entry(mount, volume, path, target, opts) do
      {:ok, _result} -> :ok
      error -> error
    end
  end

  defp delete_entry(volume_name, path, :directory, opts),
    do: delete_directory(volume_name, path, opts)

  defp delete_entry(volume_name, path, _type, opts), do: delete_file(volume_name, path, opts)

  defp storage_resource(file_id), do: %StorageEntry{id: file_id}

  defp can_read_entry?(%Entry{id: id} = entry, permission_data, opts) do
    cond do
      not mounted_entry?(entry) ->
        false

      Keyword.get(opts, :skip_permissions, false) ->
        true

      not is_binary(id) ->
        false

      true ->
        permissions(opts).grants_allow?(
          Map.get(permission_data.grants_by_id, id, []),
          permission_data.access
        )
    end
  end

  defp authorize_entry(%Entry{id: id} = entry, right, opts) when is_binary(id) do
    resource = storage_resource(id)

    cond do
      not mounted_entry?(entry) ->
        {:error, :unauthorized}

      Keyword.get(opts, :skip_permissions, false) ->
        :ok

      permissions(opts).can?(
        person_from_opts(opts),
        right,
        resource,
        Keyword.put(opts, :ancestors, entry_ancestor_resources(entry.id, opts))
      ) ->
        :ok

      true ->
        {:error, :unauthorized}
    end
  end

  defp authorize_entry(_entry, _right, opts) do
    if Keyword.get(opts, :skip_permissions, false), do: :ok, else: {:error, :unauthorized}
  end

  defp authorize_create_in_parent(volume_name, dir, opts) do
    with {:ok, %Entry{} = parent} <- nearest_existing_entry(volume_name, dir, opts) do
      authorize_entry(parent, :write, opts)
    end
  end

  defp authorize_move_destination(_volume_name, path, path, _opts), do: :ok

  defp authorize_move_destination(volume_name, path, target, opts) do
    if Path.dirname(path) == Path.dirname(target) do
      :ok
    else
      authorize_create_in_parent(volume_name, Path.dirname(target), opts)
    end
  end

  defp nearest_existing_entry(volume_name, dir, opts) do
    normalized = SourcePath.normalize_relative(dir || ".")

    case file_info(volume_name, normalized, opts) do
      {:ok, %Entry{type: :directory} = entry} ->
        {:ok, entry}

      {:ok, %Entry{type: "directory"} = entry} ->
        {:ok, entry}

      {:ok, _entry} ->
        {:error, :not_a_directory}

      {:error, :enoent} ->
        parent = Path.dirname(normalized)

        if parent == normalized do
          {:error, :not_found}
        else
          nearest_existing_entry(volume_name, parent, opts)
        end

      error ->
        error
    end
  end

  defp authorize_manage_entry(%{id: id}, opts) do
    cond do
      Keyword.get(opts, :skip_permissions, false) ->
        :ok

      permissions(opts).can?(
        person_from_opts(opts),
        :manage,
        storage_resource(id),
        Keyword.put(opts, :ancestors, entry_ancestor_resources(id, opts))
      ) ->
        :ok

      true ->
        {:error, :unauthorized}
    end
  end

  defp mounted_entry?(%Entry{id: id, mount_id: mount_id}) do
    match?({:ok, _}, Ecto.UUID.cast(id)) and match?({:ok, _}, Ecto.UUID.cast(mount_id))
  end

  defp person_from_opts(opts) do
    opts
    |> Keyword.get(:actor)
    |> ActorNormalizer.person_id()
    |> People.get_person()
  end

  defp entry_ancestor_resources(entry_id, opts) do
    entry_id
    |> entry_catalog(opts).ancestors()
    |> Enum.map(&storage_resource(&1.id))
  end

  defp normalize_grants(grants, opts) do
    grants
    |> Enum.map(&normalize_grant(&1, opts))
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_permission_changes(grants, revocations, opts) do
    normalized_grants = Enum.map(grants, &normalize_grant(&1, opts))
    normalized_revocations = Enum.map(revocations, &normalize_principal(&1, opts))

    cond do
      Enum.any?(normalized_grants, &is_nil/1) or
        Enum.any?(normalized_revocations, &is_nil/1) or
          Enum.any?(normalized_grants, &(not valid_normalized_principal?(&1))) ->
        {:error, {:invalid_permissions, :invalid_principal}}

      conflicting_principals?(normalized_grants, normalized_revocations) ->
        {:error, {:invalid_permissions, :conflicting_principals}}

      true ->
        {:ok, normalized_grants, normalized_revocations}
    end
  end

  defp normalize_principal(%{"type" => "public"}, opts),
    do: %{team_id: permissions(opts).everyone_team_id()}

  defp normalize_principal(%{type: type}, opts) when type in [:public, "public"],
    do: %{team_id: permissions(opts).everyone_team_id()}

  defp normalize_principal(%{"type" => "person", "target_id" => id}, _opts),
    do: principal(:person_id, id)

  defp normalize_principal(%{"type" => "team", "target_id" => id}, _opts),
    do: principal(:team_id, id)

  defp normalize_principal(%{type: type} = command, _opts) when type in [:person, "person"] do
    principal(:person_id, Map.get(command, :target_id) || Map.get(command, :id))
  end

  defp normalize_principal(%{type: type} = command, _opts) when type in [:team, "team"] do
    principal(:team_id, Map.get(command, :target_id) || Map.get(command, :id))
  end

  defp normalize_principal(_command, _opts), do: nil

  defp principal(key, id) do
    case parse_int(id) do
      parsed when is_integer(parsed) and parsed > 0 -> %{key => parsed}
      _other -> nil
    end
  end

  defp conflicting_principals?(grants, revocations) do
    grant_principals = MapSet.new(grants, &principal_key/1)
    revoke_principals = MapSet.new(revocations, &principal_key/1)
    not MapSet.disjoint?(grant_principals, revoke_principals)
  end

  defp principal_key(%{person_id: id}), do: {:person, id}
  defp principal_key(%{team_id: id}), do: {:team, id}

  defp valid_normalized_principal?(%{person_id: id}), do: is_integer(id) and id > 0
  defp valid_normalized_principal?(%{team_id: id}), do: is_integer(id) and id > 0

  defp normalize_grant(%{"type" => "public"}, opts),
    do: %{team_id: permissions(opts).everyone_team_id(), access_rights: ["read"]}

  defp normalize_grant(%{type: "public"}, opts),
    do: %{team_id: permissions(opts).everyone_team_id(), access_rights: ["read"]}

  defp normalize_grant(%{type: :public}, opts),
    do: %{team_id: permissions(opts).everyone_team_id(), access_rights: ["read"]}

  defp normalize_grant(
         %{"type" => "person", "target_id" => id, "access_rights" => rights},
         _opts
       ),
       do: %{person_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(%{"type" => "team", "target_id" => id, "access_rights" => rights}, _opts),
    do: %{team_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(%{type: :person, id: id, access_rights: rights}, _opts),
    do: %{person_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(%{type: type, target_id: id, access_rights: rights}, _opts)
       when type in [:person, "person"],
       do: %{person_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(%{type: :team, id: id, access_rights: rights}, _opts),
    do: %{team_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(%{type: type, target_id: id, access_rights: rights}, _opts)
       when type in [:team, "team"],
       do: %{team_id: parse_int(id), access_rights: normalize_rights(rights)}

  defp normalize_grant(_grant, _opts), do: nil

  defp parse_int(value) when is_integer(value), do: value

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _other -> nil
    end
  end

  defp parse_int(_value), do: nil

  defp normalize_rights(rights) when is_list(rights), do: Enum.map(rights, &to_string/1)
  defp normalize_rights(_rights), do: ["read"]

  defp permission_grant(%{permission: permission, origin: origin, inherited?: inherited?}, opts) do
    permission
    |> permission_grant(opts)
    |> Map.put(:inherited?, inherited?)
    |> Map.put(:origin_resource_id, origin.id)
  end

  defp permission_grant(permission, opts) do
    public? =
      permission.team_id ==
        Keyword.get_lazy(opts, :everyone_team_id, fn -> permissions(opts).everyone_team_id() end)

    %{
      id: permission.id,
      type: permission_type(permission, public?),
      target_id: to_string(permission.person_id || permission.team_id),
      name: permission_name(permission, public?),
      access_rights: permission.access_rights || []
    }
  end

  defp entry_permission_grant(grant, opts) do
    grant = permission_grant(grant, opts)

    %{
      id: grant.id,
      type: grant.type,
      target_id: grant.target_id,
      name: grant.name,
      access_rights: grant.access_rights,
      inherited?: Map.get(grant, :inherited?, false),
      origin_resource_id: Map.get(grant, :origin_resource_id)
    }
  end

  defp permission_type(_permission, true), do: "public"
  defp permission_type(%{person_id: person_id}, false) when not is_nil(person_id), do: "person"
  defp permission_type(_permission, false), do: "team"

  defp permission_name(_permission, true), do: "Public"
  defp permission_name(%{person: %{full_name: name}}, false), do: name
  defp permission_name(%{team: %{name: name}}, false), do: name
  defp permission_name(_permission, false), do: nil

  defp search_volume(volume, path, query, opts) do
    case list_entries(volume, path, opts) do
      {:ok, entries} ->
        matching =
          Enum.filter(
            entries,
            &(query == "" or String.contains?(String.downcase(&1.name), query))
          )

        children =
          entries
          |> Enum.filter(&(&1.type == :directory))
          |> Enum.flat_map(&search_volume(volume, &1.relative_path, query, opts))

        matching ++ children

      {:error, _reason} ->
        []
    end
  end

  defp search_roots(path, opts) when path in [nil, "", "/", "."],
    do: {:ok, Enum.map(list_volumes(opts), fn {volume, _root} -> {volume, "."} end)}

  defp search_roots(path, opts) when is_binary(path) do
    path = path |> SourcePath.normalize_relative() |> String.trim_trailing("/")

    case split_parent(path, opts) do
      {:error, reason} ->
        {:error, reason}

      {nil, _relative_path} ->
        {:error, :volume_required}

      {volume, relative_path} ->
        with {:ok, _absolute_path} <- resolve_path(volume, relative_path, opts) do
          {:ok, [{volume, relative_path}]}
        end
    end
  end

  defp search_roots(_path, _opts), do: {:error, :invalid_path}

  defp decode_content(request) do
    content = MapUtils.present_value(request, "content") || ""

    case MapUtils.present_value(request, "encoding") do
      "base64" ->
        case Base.decode64(content) do
          {:ok, binary} -> {:ok, binary}
          :error -> {:error, :invalid_base64}
        end

      _ ->
        {:ok, content}
    end
  end

  defp destination(request, opts) do
    path = MapUtils.present_value(request, "path") || "."

    case split_parent(path, opts) do
      {:error, reason} -> {:error, reason}
      {nil, dir} -> default_destination(dir, opts)
      {volume_name, dir} -> {:ok, {volume_name, dir}}
    end
  end

  defp default_destination(dir, opts) do
    opts
    |> Keyword.get(:storage_config, [])
    |> Keyword.get(:default_volume)
    |> case do
      volume_name when is_binary(volume_name) and volume_name != "" -> {:ok, {volume_name, dir}}
      _ -> {:error, :volume_required}
    end
  end

  defp required(request, key, error) do
    case MapUtils.present_value(request, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, error}
    end
  end

  defp split_parent(parent, opts) do
    case resolve_entry_ref(parent, opts) do
      {:ok, {volume, path}} when is_binary(volume) ->
        {volume, path}

      {:error, reason} ->
        {:error, reason}

      {:ok, _unqualified} ->
        volumes = list_volumes(opts)

        if Map.has_key?(volumes, parent) do
          {parent, "."}
        else
          SourcePath.split_source(parent, nil, volumes, opts)
        end
    end
  end

  defp parent_source(params) do
    filters = MapUtils.present_value(params, "filters") || %{}

    case MapUtils.present_value(filters, "parent") do
      parent when is_binary(parent) and parent != "" -> parent
      _ -> nil
    end
  end

  defp root_path?(params), do: MapUtils.present_value(params, "path") == "/"

  defp file_explorer(opts), do: Keyword.get(opts, :file_explorer_module, FileExplorer)
  defp entry_catalog(opts), do: Keyword.get(opts, :entry_catalog_module, EntryCatalog)
  defp permissions(opts), do: Keyword.get(opts, :permissions_module, Permissions)
  defp mime(opts), do: Keyword.get(opts, :mime_module, MIME)
end
