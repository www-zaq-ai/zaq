defmodule Zaq.ResourcePolicies.SourceInheritance do
  @moduledoc """
  Computes independent confidentiality levels from a complete source-parent DAG.

  This is pure calculation, not proof that the graph or policy rows are current or
  authorized. The caller must obtain and verify owner facts before calling it.
  An absent policy row (or a nil row) means both fields are unset. A default used
  when no explicit value exists is attributed to the requested resource. Policy
  structs must identify their map key; plain level maps must not carry resource
  coordinates. Nodes accept only the four graph fields and optional nil
  `:deleted_at` (no string-keyed or unrecognized metadata).
  """

  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies.ResourceRef

  @max_level 2_147_483_647
  @max_nodes 1000
  @max_parents 256
  @max_depth 256
  @fields [:classification_level, :clearance_level]
  @node_fields [:kind, :parents, :root, :complete, :deleted_at]
  @coordinate_fields [:resource_type, :resource_id, "resource_type", "resource_id"]

  @doc "Builds a graph from a verified storage entry and its ordered nearest-first ancestors."
  def storage_graph(resource, kind, ancestors) do
    nodes =
      [resource | ancestors]
      |> Enum.zip(ancestors ++ [nil])
      |> Map.new(fn {ref, parent} ->
        {ref,
         %{
           kind: if(ref == resource, do: kind, else: :folder),
           parents: List.wrap(parent),
           root: is_nil(parent),
           complete: true
         }}
      end)

    %{resource: resource, nodes: nodes}
  end

  @doc "Resolves validated source ancestry and policy overrides without performing I/O."
  @spec resolve(term(), term(), term()) ::
          {:ok,
           %{
             resource: ResourceRef.t(),
             classification_level: integer(),
             clearance_level: integer(),
             sources: map()
           }}
          | {:error,
             :invalid_source_graph
             | :source_graph_limit
             | :invalid_policy
             | :invalid_confidentiality_defaults}
  def resolve(graph, policy_map, defaults) do
    with {:ok, resource, nodes} <- validate_graph(graph),
         {:ok, policies} <- validate_policies(nodes, policy_map),
         :ok <- validate_defaults(defaults) do
      {classification_level, classification_sources} =
        resolve_field(resource, :classification_level, nodes, policies, defaults)

      {clearance_level, clearance_sources} =
        resolve_field(resource, :clearance_level, nodes, policies, defaults)

      {:ok,
       %{
         resource: resource,
         classification_level: classification_level,
         clearance_level: clearance_level,
         sources: %{
           classification_level: classification_sources,
           clearance_level: clearance_sources
         }
       }}
    end
  end

  @doc """
  Validates the shape, scope, connectivity and limits of a source-parent graph.

  Returns its canonical resource and nodes without reading policies or computing
  levels. This does not establish current owner authority, existence, or ACL access.
  """
  @spec validate_graph(term()) ::
          {:ok, ResourceRef.t(), map()}
          | {:error, :invalid_source_graph | :source_graph_limit}
  def validate_graph(%{resource: resource, nodes: nodes})
      when is_map(nodes) and not is_struct(nodes) do
    cond do
      map_size(nodes) > @max_nodes ->
        {:error, :source_graph_limit}

      not Map.has_key?(nodes, resource) ->
        {:error, :invalid_source_graph}

      true ->
        with {:ok, scope} <- source_scope(resource),
             :ok <- validate_nodes(nodes, scope),
             {:ok, seen} <- walk(resource, nodes, %{}, MapSet.new()),
             true <- map_size(seen) == map_size(nodes) do
          {:ok, resource, nodes}
        else
          {:error, _} = error -> error
          false -> {:error, :invalid_source_graph}
        end
    end
  end

  def validate_graph(_), do: {:error, :invalid_source_graph}

  defp source_scope({"storage_entry", _} = ref) do
    if ResourceRef.new(ref) == {:ok, ref},
      do: {:ok, :storage_entry},
      else: {:error, :invalid_source_graph}
  end

  defp source_scope({"data_source", _} = ref) do
    with {:ok, ^ref} <- ResourceRef.new(ref),
         {:ok, %{provider: provider, config_id: config_id}} <-
           ResourceRef.decode_data_source(ref) do
      {:ok, {:data_source, provider, config_id}}
    else
      _ -> {:error, :invalid_source_graph}
    end
  end

  defp source_scope(_), do: {:error, :invalid_source_graph}

  defp validate_nodes(nodes, scope) do
    Enum.reduce_while(nodes, :ok, fn {ref, node}, _ ->
      case validate_node(ref, node, nodes, scope) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_node(
         ref,
         %{kind: kind, parents: parents, root: root, complete: true} = node,
         nodes,
         scope
       )
       when kind in [:file, :folder] and is_list(parents) and is_boolean(root) do
    cond do
      length(parents) > @max_parents ->
        {:error, :source_graph_limit}

      not valid_node_shape?(node) or length(parents) != MapSet.size(MapSet.new(parents)) or
        source_scope(ref) != {:ok, scope} or
          not Enum.all?(parents, &valid_parent?(&1, nodes, scope)) ->
        {:error, :invalid_source_graph}

      true ->
        :ok
    end
  end

  defp validate_node(_, _, _, _), do: {:error, :invalid_source_graph}

  defp valid_node_shape?(%{kind: kind, parents: parents, root: root} = node) do
    not is_struct(node) and Enum.all?(Map.keys(node), &(&1 in @node_fields)) and
      Map.get(node, :deleted_at) == nil and
      if root, do: kind == :folder and parents == [], else: parents != []
  end

  defp valid_parent?(parent, nodes, scope),
    do: source_scope(parent) == {:ok, scope} and match?(%{kind: :folder}, Map.get(nodes, parent))

  # The memo records the longest route from each node to a root. A short route
  # through a shared ancestor must not mask another branch exceeding the limit.
  defp walk(ref, nodes, memo, visiting) do
    cond do
      MapSet.member?(visiting, ref) ->
        {:error, :invalid_source_graph}

      Map.has_key?(memo, ref) ->
        {:ok, memo}

      true ->
        parents = nodes |> Map.fetch!(ref) |> Map.fetch!(:parents)
        visiting = MapSet.put(visiting, ref)

        with {:ok, memo} <- walk_parents(parents, nodes, memo, visiting),
             do: record_depth(ref, parents, memo)
    end
  end

  defp record_depth(ref, parents, memo) do
    depth = Enum.reduce(parents, 0, fn parent, acc -> max(acc, Map.fetch!(memo, parent) + 1) end)

    if depth <= @max_depth,
      do: {:ok, Map.put(memo, ref, depth)},
      else: {:error, :source_graph_limit}
  end

  defp walk_parents(parents, nodes, memo, visiting) do
    Enum.reduce_while(parents, {:ok, memo}, fn parent, {:ok, memo} ->
      case walk(parent, nodes, memo, visiting) do
        {:ok, memo} -> {:cont, {:ok, memo}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_policies(nodes, policy_map)
       when is_map(policy_map) and not is_struct(policy_map) do
    Enum.reduce_while(nodes, {:ok, %{}}, fn {ref, _node}, {:ok, acc} ->
      case policy_values(ref, Map.get(policy_map, ref)) do
        {:ok, policy} -> {:cont, {:ok, Map.put(acc, ref, policy)}}
        :error -> {:halt, {:error, :invalid_policy}}
      end
    end)
  end

  defp validate_policies(_, _), do: {:error, :invalid_policy}

  defp policy_values(_, nil), do: {:ok, %{classification_level: nil, clearance_level: nil}}

  defp policy_values({type, id}, %ResourcePolicy{resource_type: type, resource_id: id} = policy),
    do: validate_levels(policy, true)

  defp policy_values(_, policy) when is_map(policy) and not is_struct(policy) do
    if Enum.any?(@coordinate_fields, &Map.has_key?(policy, &1)),
      do: :error,
      else: validate_levels(policy, true)
  end

  defp policy_values(_, _), do: :error

  defp validate_levels(values, allow_nil?) do
    if Enum.all?(@fields, fn field ->
         Map.has_key?(values, field) and valid_level?(Map.get(values, field), allow_nil?)
       end) do
      {:ok, Map.take(values, @fields)}
    else
      :error
    end
  end

  defp valid_level?(nil, true), do: true

  defp valid_level?(value, _) when is_integer(value) and value >= 0 and value <= @max_level,
    do: true

  defp valid_level?(_, _), do: false

  defp validate_defaults(defaults) when is_map(defaults) and not is_struct(defaults) do
    case validate_levels(defaults, false) do
      {:ok, _} -> :ok
      :error -> {:error, :invalid_confidentiality_defaults}
    end
  end

  defp validate_defaults(_), do: {:error, :invalid_confidentiality_defaults}

  defp resolve_field(resource, field, nodes, policies, defaults) do
    {contribution, _memo} = contributions(resource, field, nodes, policies, %{})

    case contribution do
      nil -> {Map.fetch!(defaults, field), [resource]}
      {level, sources} -> {level, sources |> MapSet.to_list() |> Enum.sort()}
    end
  end

  defp contributions(ref, field, nodes, policies, memo) do
    case Map.fetch(memo, ref) do
      {:ok, contribution} ->
        {contribution, memo}

      :error ->
        own = policies |> Map.fetch!(ref) |> Map.fetch!(field)

        {contribution, memo} =
          if own != nil do
            {{own, MapSet.new([ref])}, memo}
          else
            parents = nodes |> Map.fetch!(ref) |> Map.fetch!(:parents)
            parent_contributions(parents, field, nodes, policies, memo)
          end

        {contribution, Map.put(memo, ref, contribution)}
    end
  end

  defp parent_contributions(parents, field, nodes, policies, memo) do
    Enum.reduce(parents, {nil, memo}, fn parent, {best, memo} ->
      {candidate, memo} = contributions(parent, field, nodes, policies, memo)
      {combine(best, candidate), memo}
    end)
  end

  defp combine(nil, candidate), do: candidate
  defp combine(best, nil), do: best
  defp combine({left, _} = best, {right, _}) when left > right, do: best
  defp combine({left, _}, {right, _} = candidate) when left < right, do: candidate
  defp combine({level, left}, {level, right}), do: {level, MapSet.union(left, right)}
end
