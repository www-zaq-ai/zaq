defmodule Zaq.Engine.Extension.UI.ViewGraph do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiNode, UiRegion, UiView}
  alias Zaq.Engine.Extension.UI.Registry

  @max_nodes 256
  @max_regions_per_node 4
  @max_regions 256
  @max_references 255
  @max_depth 8

  @enforce_keys [:root_id, :nodes]
  defstruct [:root_id, :nodes]

  @type entry :: %{node: UiNode.t(), profile: Registry.profile()}
  @type t :: %__MODULE__{root_id: pos_integer(), nodes: %{pos_integer() => entry()}}
  @type error ::
          :invalid_graph
          | :invalid_region
          | :unsupported_renderer
          | :view_too_large
          | :view_too_deep

  @doc """
  Checks identity, selected profiles, regions and reachability before a caller
  interprets the view. Child order is preserved and errors contain no peer data.
  """
  @spec build(UiView.t(), Registry.t()) :: {:ok, t()} | {:error, error()}
  def build(%UiView{root_node_id: root_id, nodes: nodes}, registry) do
    if Enum.count_until(nodes, @max_nodes + 1) > @max_nodes do
      {:error, :view_too_large}
    else
      with {:ok, index} <- index_nodes(nodes, registry),
           :ok <- validate_root_and_parents(root_id, index),
           {:ok, visited} <- count_reachable(root_id, index.nodes, 1),
           true <- visited == map_size(index.nodes) do
        {:ok, %__MODULE__{root_id: root_id, nodes: index.nodes}}
      else
        false -> {:error, :invalid_graph}
        {:error, _reason} = error -> error
      end
    end
  end

  defp index_nodes(nodes, registry) do
    initial = %{nodes: %{}, children: MapSet.new(), region_count: 0}

    Enum.reduce_while(nodes, {:ok, initial}, fn node, {:ok, index} ->
      case index_node(node, registry, index) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp index_node(%UiNode{node_id: id} = node, registry, index) when is_integer(id) and id > 0 do
    with false <- Map.has_key?(index.nodes, id),
         {:ok, index} <- count_regions(node.regions, index),
         {:ok, profile} <- Registry.fetch(registry, node.renderer_key),
         {:ok, children} <- index_regions(node.regions, Map.get(profile, :regions, %{}), index) do
      entry = %{node: node, profile: profile}
      {:ok, %{index | nodes: Map.put(index.nodes, id, entry), children: children}}
    else
      true -> {:error, :invalid_graph}
      :error -> {:error, :unsupported_renderer}
      {:error, _reason} = error -> error
    end
  end

  defp index_node(_node, _registry, _index), do: {:error, :invalid_graph}

  defp count_regions(regions, index) do
    count = Enum.count_until(regions, @max_regions_per_node + 1)
    total = index.region_count + count

    if count > @max_regions_per_node or total > @max_regions do
      {:error, :view_too_large}
    else
      {:ok, %{index | region_count: total}}
    end
  end

  defp index_regions(regions, rules, index) do
    with {:ok, remaining, children} <-
           Enum.reduce_while(regions, {:ok, rules, index.children}, &index_region/2),
         :ok <- require_regions(remaining) do
      {:ok, children}
    end
  end

  defp require_regions(remaining) do
    if Enum.any?(remaining, fn {_name, {presence, _min, _max}} -> presence == :required end),
      do: {:error, :invalid_region},
      else: :ok
  end

  defp index_region(%UiRegion{name: name, child_ids: ids}, {:ok, remaining, children}) do
    available = @max_references - MapSet.size(children)
    count = Enum.count_until(ids, available + 1)

    with :ok <- check_reference_budget(count, available),
         {rule, remaining} when not is_nil(rule) <- Map.pop(remaining, name),
         :ok <- check_child_count(count, rule),
         {:ok, children} <- add_children(ids, children) do
      {:cont, {:ok, remaining, children}}
    else
      {nil, _remaining} -> {:halt, {:error, :invalid_region}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp index_region(_region, _state), do: {:halt, {:error, :invalid_region}}

  defp check_reference_budget(count, available) when count <= available, do: :ok
  defp check_reference_budget(_count, _available), do: {:error, :view_too_large}

  defp check_child_count(count, {_presence, min, max})
       when count >= min and (max == :many or count <= max),
       do: :ok

  defp check_child_count(_count, _rule), do: {:error, :invalid_region}

  defp add_children(ids, children) do
    Enum.reduce_while(ids, {:ok, children}, fn
      id, {:ok, seen} when is_integer(id) and id > 0 ->
        if MapSet.member?(seen, id) do
          {:halt, {:error, :invalid_graph}}
        else
          {:cont, {:ok, MapSet.put(seen, id)}}
        end

      _id, _seen ->
        {:halt, {:error, :invalid_graph}}
    end)
  end

  defp validate_root_and_parents(root, %{nodes: nodes, children: children}) do
    if Map.has_key?(nodes, root) and not MapSet.member?(children, root) and
         map_size(nodes) == MapSet.size(children) + 1 and
         Enum.all?(children, &Map.has_key?(nodes, &1)) do
      :ok
    else
      {:error, :invalid_graph}
    end
  end

  defp count_reachable(_id, _nodes, depth) when depth > @max_depth, do: {:error, :view_too_deep}

  defp count_reachable(id, nodes, depth) do
    %{node: node} = Map.fetch!(nodes, id)

    Enum.reduce_while(node.regions, {:ok, 1}, fn region, {:ok, count} ->
      case count_children(region.child_ids, nodes, depth + 1, count) do
        {:ok, visited} -> {:cont, {:ok, visited}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp count_children(children, nodes, depth, count) do
    Enum.reduce_while(children, {:ok, count}, fn child_id, {:ok, count} ->
      case count_reachable(child_id, nodes, depth) do
        {:ok, visited} -> {:cont, {:ok, count + visited}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end
end
