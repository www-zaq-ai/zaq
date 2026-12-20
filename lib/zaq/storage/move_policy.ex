defmodule Zaq.Storage.MovePolicy do
  @moduledoc """
  Compares a mounted entry's effective confidentiality before and after a move.

  Storage supplies current catalog entries within the mounted mutation.
  Disk ancestry is a single chain: a descendant inherits through the moved
  entry or overrides it, so comparing the moved entry covers the subtree.
  """

  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.SourceInheritance
  alias Zaq.Storage.EntryCatalog
  alias Zaq.System, as: SystemConfig

  @fields [:classification_level, :clearance_level]

  @doc "Returns whether changing the entry's direct parent changes either policy field."
  def changes?(mount, entry, destination) do
    with {:ok, current} <- EntryCatalog.verified_ancestry(mount, entry.id),
         {:ok, target} <- EntryCatalog.verified_ancestry(mount, destination.id),
         parents = [destination.id | target.ancestor_ids],
         true <- entry.id not in parents || {:error, :invalid_storage_move},
         current_graph = graph(entry, current.ancestor_ids),
         next_graph = graph(entry, parents),
         {:ok, policies} <-
           ResourcePolicies.fetch_many(
             Map.keys(current_graph.nodes) ++ Map.keys(next_graph.nodes)
           ),
         {:ok, defaults} <- SystemConfig.get_confidentiality_defaults(),
         {:ok, current_policy} <- SourceInheritance.resolve(current_graph, policies, defaults),
         {:ok, next_policy} <- SourceInheritance.resolve(next_graph, policies, defaults) do
      {:ok, Map.take(current_policy, @fields) != Map.take(next_policy, @fields)}
    end
  end

  defp graph(entry, parents) do
    kind = if entry.type in [:directory, "directory"], do: :folder, else: :file

    SourceInheritance.storage_graph(
      {"storage_entry", entry.id},
      kind,
      Enum.map(parents, &{"storage_entry", &1})
    )
  end
end
