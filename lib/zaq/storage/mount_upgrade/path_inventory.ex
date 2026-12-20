defmodule Zaq.Storage.MountUpgrade.PathInventory do
  @moduledoc """
  Verifies current path mappings before a classified legacy tree can be bound.

  Composes the complete-snapshot classifier with FileExplorer's read-only physical
  path boundary. Every otherwise-clean legacy entry must retain its normalized
  physical relative path and root. Missing paths remain explicit; a tombstone does
  not assert the current filesystem kind. Ambiguous and already-bound identities
  produce no binding evidence.

  A known path contradiction refuses the complete inventory, never silently
  reparents an identity or makes a second ownership decision. No catalog, grant or
  report is changed. This unlocked observation must be repeated under the offline
  writer's operational freeze before any binding or cleanup.
  """

  alias Zaq.Storage.FileExplorer
  alias Zaq.Storage.MountUpgrade.Classifier

  @doc "Returns classification and complete clean-path evidence, or refuses the snapshot."
  @spec inventory(term()) :: {:ok, map()} | {:error, term()}
  def inventory(snapshot) do
    with {:ok, classification} <- Classifier.classify(snapshot),
         {:ok, paths} <- inventory_paths(snapshot.entries, classification.trees) do
      {:ok, %{classification: classification, paths: paths}}
    end
  end

  defp inventory_paths(entries, trees) do
    roots =
      trees |> Enum.filter(&(&1.status == :unambiguous)) |> Map.new(&{&1.volume, &1.root_path})

    entries
    |> Enum.filter(&(is_nil(&1.mount_id) and Map.has_key?(roots, &1.volume)))
    |> Enum.sort_by(& &1.id)
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, paths} ->
      root = Map.fetch!(roots, entry.volume)

      case inspect_entry(entry, root) do
        {:ok, path} -> {:cont, {:ok, [path | paths]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, paths} -> {:ok, Enum.reverse(paths)}
      error -> error
    end
  end

  defp inspect_entry(entry, root) do
    opts = [storage_config: [base_path: root, volumes: %{entry.volume => root}]]

    with {:ok, path} <- FileExplorer.inspect_root_path(entry.volume, entry.relative_path, opts),
         :ok <- validate_mapping(entry, root, path) do
      {:ok, Map.put(path, :entry_id, entry.id)}
    else
      {:error, reason} -> {:error, {:unsafe_catalog_path, entry.id, reason}}
    end
  end

  defp validate_mapping(entry, root, path) do
    cond do
      root != path.root_path ->
        {:error, :root_changed}

      entry.relative_path != path.relative_path ->
        {:error, :canonical_path_changed}

      is_nil(entry.deleted_at) and not compatible_kind?(entry.kind, path.kind) ->
        {:error, :kind_changed}

      true ->
        :ok
    end
  end

  defp compatible_kind?(_expected, :missing), do: true
  defp compatible_kind?("file", :file), do: true
  defp compatible_kind?("directory", :directory), do: true
  defp compatible_kind?(_expected, _observed), do: false
end
