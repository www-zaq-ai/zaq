defmodule Zaq.ResourcePolicies.SourceResolver do
  @moduledoc """
  Resolves source confidentiality from current, authorized owner ancestry.

  A document binding or signed Record is only an exact route locator. Every route
  must be refreshed through Channels before reading policy rows; a signature alone
  does not establish current ownership. Results are snapshots, not permission grants.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Events.TrustedContext
  alias Zaq.Ingestion.{Document, SourceBinding}
  alias Zaq.NodeRouter
  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.{ResourceRef, SourceInheritance}
  alias Zaq.System, as: SystemConfig

  @max_batch 1000
  @max_nodes 1000
  @max_links 256

  @doc "Resolves one source using its current owner route and independent policy fields."
  @spec resolve(term(), map()) :: {:ok, map()} | {:error, term()}
  def resolve(input, context \\ %{}) do
    with {:ok, key} <- request_key(input),
         {:ok, results} <- resolve_many([input], context) do
      {:ok, Map.fetch!(results, key)}
    end
  end

  @doc "Resolves distinct requested coordinates in bounded reads; any failed route fails the batch."
  @spec resolve_many([term()], map()) :: {:ok, map()} | {:error, term()}
  def resolve_many(inputs, context \\ %{})
  def resolve_many([], _context), do: {:ok, %{}}

  def resolve_many(inputs, context) when is_list(inputs) and is_map(context) do
    with {:ok, requests, bindings, proofs} <- verified_inputs(inputs, context),
         {:ok, policies} <- load_policies(proofs),
         {:ok, defaults} <- SystemConfig.get_confidentiality_defaults(),
         {:ok, resolved} <- calculate(proofs, policies, defaults) do
      requested_results(requests, bindings, resolved)
    end
  end

  def resolve_many(_, _), do: {:error, :invalid_resource}

  @doc "Verifies a source's current owner and returns its policy target without reading levels."
  def verify_target(input, context) when is_map(context) do
    with {:ok, {ref, _kind}} <- verify_target_kind(input, context), do: {:ok, ref}
  end

  @doc "Verifies a source policy target and returns the kind attested by its owner."
  def verify_target_kind(input, context) when is_map(context) do
    with {:ok, _, _, proofs} <- verified_inputs([input], context) do
      [{graph, _revision}] = Map.values(proofs)
      {:ok, {graph.resource, Map.fetch!(graph.nodes, graph.resource).kind}}
    end
  end

  defp verified_inputs(inputs, context) do
    with {:ok, requests, documents} <- normalize_inputs(inputs),
         {:ok, bindings} <- SourceBinding.from_documents(documents),
         {:ok, routes} <- collect_routes(requests, bindings),
         {:ok, proofs} <- refresh_routes(routes, TrustedContext.normalize(context)) do
      {:ok, requests, bindings, proofs}
    end
  end

  defp request_key(%Document{id: id}), do: document_key(id)
  defp request_key({"document", id}), do: document_key(id)
  defp request_key(%SourceBinding{resource: ref}), do: ResourceRef.new(ref)
  defp request_key({:disk_source, id, _config_id}), do: ResourceRef.new({"storage_entry", id})

  defp request_key(%Record{} = record) do
    case record_route(record) do
      {:ok, route} -> {:ok, route.resource}
      error -> error
    end
  end

  defp request_key({"storage_entry", _} = ref) do
    case ResourceRef.new(ref) do
      {:ok, _} -> {:error, :source_route_required}
      error -> error
    end
  end

  defp request_key(ref) do
    case ResourceRef.new(ref) do
      {:ok, {"data_source", _} = source} -> {:ok, source}
      {:ok, _} -> {:error, :unsupported_resource}
      error -> error
    end
  end

  defp document_key(id), do: document_id(id)

  defp document_id(id) when is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807,
    do: {:ok, {"document", Integer.to_string(id)}}

  defp document_id(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {number, ""} ->
        if Integer.to_string(number) == id,
          do: document_id(number),
          else: {:error, :unresolved_source}

      _ ->
        {:error, :unresolved_source}
    end
  end

  defp document_id(_), do: {:error, :unresolved_source}

  defp normalize_inputs(inputs) do
    initial = %{requests: %{}, documents: MapSet.new(), routes: MapSet.new()}

    Enum.reduce_while(inputs, {:ok, initial}, fn input, {:ok, state} ->
      case add_normalized_input(state, input) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, state} -> {:ok, state.requests, MapSet.to_list(state.documents)}
      error -> error
    end
  end

  defp add_normalized_input(state, input) do
    case normalize_input(input) do
      {:ok, key, route} -> add_request(state, key, route)
      error -> error
    end
  end

  defp add_request(state, key, route) do
    document? = elem(key, 0) == "document"

    documents =
      if document?,
        do: MapSet.put(state.documents, String.to_integer(elem(key, 1))),
        else: state.documents

    routes = if document?, do: state.routes, else: MapSet.put(state.routes, route_identity(route))

    if MapSet.size(documents) + MapSet.size(routes) > @max_batch do
      {:error, :source_batch_too_large}
    else
      case merge_requested_route(Map.get(state.requests, key, %{}), route) do
        {:ok, requested} ->
          {:ok,
           %{
             state
             | documents: documents,
               routes: routes,
               requests: Map.put(state.requests, key, requested)
           }}

        error ->
          error
      end
    end
  end

  defp merge_requested_route(requested, nil), do: {:ok, requested}

  defp merge_requested_route(requested, route) do
    key = route_identity(route)

    case Map.get(requested, key) do
      nil ->
        {:ok, Map.put(requested, key, route)}

      known ->
        if compatible_route?(known, route) do
          {:ok, Map.put(requested, key, if(known.kind, do: known, else: route))}
        else
          {:error, :invalid_source_identity}
        end
    end
  end

  defp route_identity(route), do: {route.provider, route.config_id, route.provider_record_id}

  defp compatible_route?(known, route) do
    known.resource == route.resource and
      (known.kind == route.kind or is_nil(known.kind) or is_nil(route.kind))
  end

  defp normalize_input(input) do
    with {:ok, key} <- request_key(input),
         {:ok, route} <- input_route(input) do
      {:ok, key, route}
    end
  end

  defp input_route(%Document{}), do: {:ok, nil}
  defp input_route({"document", _}), do: {:ok, nil}
  defp input_route(%SourceBinding{} = binding), do: validate_route(binding, :file)
  defp input_route(%Record{} = record), do: record_route(record)

  defp input_route({:disk_source, id, config_id}) do
    with {:ok, {"channel_config", config_id}} <- ResourceRef.new({"channel_config", config_id}),
         {:ok, resource} <- source_ref("disk", config_id, id) do
      {:ok,
       %{
         resource: resource,
         provider: "disk",
         config_id: config_id,
         provider_record_id: id,
         kind: nil
       }}
    end
  end

  defp input_route({"data_source", _} = ref) do
    with {:ok, route} <- ResourceRef.decode_data_source(ref) do
      {:ok, Map.put(route, :resource, ref) |> Map.put(:kind, nil)}
    end
  end

  defp input_route(_), do: {:error, :unsupported_resource}

  defp record_route(record) do
    with {:ok, claims} <- Provenance.verify_source(record),
         kind when kind in ["file", "folder"] <- claims["kind"],
         {:ok, resource} <-
           source_ref(claims["provider"], claims["config_id"], claims["provider_record_id"]),
         {:ok, route} <-
           validate_route(
             %{
               resource: resource,
               provider: claims["provider"],
               config_id: claims["config_id"],
               provider_record_id: claims["provider_record_id"],
               kind: String.to_existing_atom(kind)
             },
             String.to_existing_atom(kind)
           ) do
      {:ok, route}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_source_provenance}
    end
  end

  defp validate_route(
         %{
           resource: resource,
           provider: provider,
           config_id: config_id,
           provider_record_id: native_id,
           kind: kind
         } = route,
         expected_kind
       ) do
    with true <- kind == expected_kind,
         {:ok, ^resource} <- ResourceRef.new(resource),
         {:ok, ^resource} <- source_ref(provider, config_id, native_id) do
      {:ok, Map.take(route, [:resource, :provider, :config_id, :provider_record_id, :kind])}
    else
      _ -> {:error, :invalid_source_identity}
    end
  end

  defp source_ref("disk", config_id, native_id) do
    with {:ok, {"channel_config", ^config_id}} <- ResourceRef.new({"channel_config", config_id}) do
      ResourceRef.new({"storage_entry", native_id})
    end
  end

  defp source_ref(provider, config_id, native_id),
    do: ResourceRef.data_source(provider, config_id, native_id)

  defp collect_routes(requests, bindings) do
    routes =
      Enum.flat_map(requests, fn {key, requested} ->
        requested_routes(key, requested, bindings)
      end)

    Enum.reduce_while(routes, {:ok, %{}}, fn route, {:ok, acc} ->
      case add_owner_route(acc, route) do
        {:ok, merged} -> {:cont, {:ok, merged}}
        error -> {:halt, error}
      end
    end)
  end

  defp requested_routes({"document", id}, _requested, bindings),
    do: [bindings |> Map.fetch!(String.to_integer(id)) |> Map.from_struct()]

  defp requested_routes(_key, requested, _bindings), do: Map.values(requested)

  defp add_owner_route(routes, route) do
    case validate_route(route, route.kind) do
      {:ok, valid} -> merge_owner_route(routes, valid)
      error -> error
    end
  end

  defp merge_owner_route(routes, route) do
    key = route_identity(route)
    known = Map.get(routes, key)

    cond do
      known && not compatible_route?(known, route) ->
        {:error, :invalid_source_identity}

      map_size(routes) >= @max_batch and not known ->
        {:error, :source_batch_too_large}

      true ->
        preferred = if known && known.kind, do: known, else: route
        {:ok, Map.put(routes, key, preferred)}
    end
  end

  defp refresh_routes(routes, context) do
    Enum.reduce_while(routes, {:ok, %{}}, fn {key, route}, {:ok, acc} ->
      case refresh_owner_route(route, context) do
        {:ok, graph, revision} -> {:cont, {:ok, Map.put(acc, key, {graph, revision})}}
        error -> {:halt, error}
      end
    end)
  end

  defp refresh_owner_route(route, context) do
    opts = [action: :data_source_ancestry, confidential: true]

    opts =
      if context.skip_permissions == true,
        do: Keyword.put(opts, :skip_permissions, true),
        else: opts

    event =
      Event.new(
        %{
          provider: route.provider,
          params: %{"config_id" => route.config_id, "file_id" => route.provider_record_id}
        },
        :channels,
        actor: context.actor,
        opts: opts
      )

    case NodeRouter.dispatch(event) do
      %Event{response: {:ok, proof}} -> validate_proof(proof, route)
      %Event{response: {:error, _} = error} -> error
      {:error, _} = error -> error
      _ -> {:error, :invalid_source_proof}
    end
  end

  defp validate_proof(%{record: %Record{} = record, parent_revision: revision} = proof, route) do
    with {:ok, claims} <- validate_current_record(record, route, revision),
         {:ok, graph} <- proof_graph(proof, route, claims),
         {:ok, resource} <- proof_resource(proof, route),
         true <- resource == graph.resource,
         {:ok, _, _} <- SourceInheritance.validate_graph(graph) do
      {:ok, graph, revision}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_source_proof}
    end
  end

  defp validate_proof(_, _), do: {:error, :invalid_source_proof}

  defp validate_current_record(record, route, revision) do
    with true <- is_binary(revision) and byte_size(revision) in 1..1024,
         true <-
           is_nil(record.deleted_at) and
             record.lifecycle_state not in [:deleted, "deleted", :tombstone, "tombstone"],
         true <-
           record.kind in [:file, :folder] and
             (is_nil(route.kind) or route.kind == record.kind),
         {:ok, claims} <- Provenance.verify_source(record),
         true <- claims_match_route?(claims, record, route, revision) do
      {:ok, claims}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_source_proof}
    end
  end

  defp claims_match_route?(claims, record, route, revision) do
    claims["provider"] == route.provider and claims["config_id"] == route.config_id and
      claims["provider_record_id"] == route.provider_record_id and
      claims["parent_revision"] == revision and record.id == route.provider_record_id and
      claims["kind"] == Atom.to_string(record.kind)
  end

  defp proof_resource(%{resource: {"storage_entry", _} = resource}, %{
         provider: "disk",
         resource: expected
       }) do
    if resource == expected, do: {:ok, resource}, else: {:error, :invalid_source_proof}
  end

  defp proof_resource(
         %{resource: %{provider: provider, config_id: config_id, provider_record_id: id}},
         %{provider: provider, config_id: config_id, provider_record_id: id, resource: expected}
       ) do
    case ResourceRef.data_source(provider, config_id, id) do
      {:ok, ^expected} -> {:ok, expected}
      _ -> {:error, :invalid_source_proof}
    end
  end

  defp proof_resource(_, _), do: {:error, :invalid_source_proof}

  defp proof_graph(%{ancestors: ancestors}, %{provider: "disk"} = route, claims)
       when is_list(ancestors) do
    refs = [route.resource | ancestors]

    cond do
      length(ancestors) > @max_links ->
        {:error, :source_graph_limit}

      not valid_disk_chain?(refs, claims) ->
        {:error, :invalid_source_graph}

      true ->
        {:ok,
         SourceInheritance.storage_graph(
           route.resource,
           String.to_existing_atom(claims["kind"]),
           ancestors
         )}
    end
  end

  defp proof_graph(%{nodes: nodes}, %{provider: "google_drive"} = route, claims)
       when is_list(nodes) do
    cond do
      length(nodes) > @max_nodes ->
        {:error, :source_graph_limit}

      not Enum.all?(nodes, &valid_drive_node?/1) ->
        {:error, :invalid_source_graph}

      length(Enum.uniq_by(nodes, & &1.native_id)) != length(nodes) ->
        {:error, :invalid_source_graph}

      true ->
        build_drive_graph(nodes, route, claims)
    end
  end

  defp proof_graph(_, _, _), do: {:error, :invalid_source_proof}

  defp valid_disk_chain?([_target | ancestors] = refs, claims) do
    direct_parent = if ancestors == [], do: [], else: [elem(hd(ancestors), 1)]

    length(Enum.uniq(refs)) == length(refs) and
      Enum.all?(refs, fn ref ->
        match?({"storage_entry", _}, ref) and ResourceRef.new(ref) == {:ok, ref}
      end) and
      claims["parent_ids"] == direct_parent and
      (ancestors != [] or claims["kind"] == "folder")
  end

  defp valid_drive_node?(
         %{
           native_id: id,
           kind: kind,
           parent_ids: parents,
           root: root,
           complete: true,
           revision: revision
         } = node
       )
       when is_binary(id) and kind in ["file", "folder"] and is_list(parents) and
              is_boolean(root) and is_binary(revision) do
    byte_size(id) > 0 and byte_size(revision) > 0 and byte_size(revision) <= 1024 and
      is_nil(Map.get(node, :deleted_at)) and valid_drive_parents?(parents)
  end

  defp valid_drive_node?(_), do: false

  defp valid_drive_parents?(parents) do
    length(parents) <= @max_links and Enum.all?(parents, &is_binary/1) and
      length(Enum.uniq(parents)) == length(parents)
  end

  defp build_drive_graph(nodes, route, claims) do
    target = Enum.find(nodes, &(&1.native_id == route.provider_record_id))

    if target && target.kind == claims["kind"] &&
         Enum.sort(target.parent_ids) == Enum.sort(claims["parent_ids"]) do
      collect_drive_nodes(nodes, route)
    else
      {:error, :invalid_source_graph}
    end
  end

  defp collect_drive_nodes(nodes, route) do
    Enum.reduce_while(nodes, {:ok, %{}}, fn node, {:ok, acc} ->
      case normalized_drive_node(node, route) do
        {:ok, ref, normalized} -> {:cont, {:ok, Map.put(acc, ref, normalized)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, graph_nodes} -> {:ok, %{resource: route.resource, nodes: graph_nodes}}
      error -> error
    end
  end

  defp normalized_drive_node(node, route) do
    with {:ok, ref} <- source_ref(route.provider, route.config_id, node.native_id),
         {:ok, parents} <- drive_parents(node.parent_ids, route) do
      {:ok, ref,
       %{
         kind: String.to_existing_atom(node.kind),
         parents: parents,
         root: node.root,
         complete: true
       }}
    else
      _ -> {:error, :invalid_source_graph}
    end
  end

  defp drive_parents(ids, route) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, refs} ->
      case source_ref(route.provider, route.config_id, id) do
        {:ok, ref} -> {:cont, {:ok, [ref | refs]}}
        _ -> {:halt, {:error, :invalid_source_graph}}
      end
    end)
  end

  defp load_policies(proofs) do
    proofs
    |> Map.values()
    |> Enum.flat_map(fn {graph, _} -> Map.keys(graph.nodes) end)
    |> ResourcePolicies.fetch_many()
  end

  defp calculate(proofs, policies, defaults) do
    Enum.reduce_while(proofs, {:ok, %{}}, fn {key, {graph, revision}}, {:ok, acc} ->
      case SourceInheritance.resolve(graph, policies, defaults) do
        {:ok, result} ->
          {:cont, {:ok, Map.put(acc, key, {graph, Map.put(result, :parent_revision, revision)})}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, resolved} ->
        agree_on_shared_resources(resolved)

      error ->
        error
    end
  end

  defp agree_on_shared_resources(resolved) do
    consistent? =
      resolved
      |> Map.values()
      |> Enum.group_by(fn {graph, _result} -> graph.resource end)
      |> Enum.all?(fn {_resource, snapshots} -> length(Enum.uniq(snapshots)) == 1 end)

    if consistent?, do: {:ok, resolved}, else: {:error, :source_changed_during_resolution}
  end

  defp requested_results(requests, bindings, resolved) do
    Enum.reduce_while(requests, {:ok, %{}}, fn {key, requested}, {:ok, acc} ->
      routes =
        if elem(key, 0) == "document",
          do: [Map.from_struct(Map.fetch!(bindings, String.to_integer(elem(key, 1))))],
          else: Map.values(requested)

      snapshots =
        Enum.map(routes, fn route ->
          Map.fetch!(resolved, {route.provider, route.config_id, route.provider_record_id})
        end)

      canonical = hd(snapshots)

      if Enum.all?(snapshots, &(&1 == canonical)) do
        {_graph, result} = canonical
        {:cont, {:ok, Map.put(acc, key, result)}}
      else
        {:halt, {:error, :source_changed_during_resolution}}
      end
    end)
  end
end
