defmodule Zaq.Channels.JidoConnectBridge.GoogleDriveAncestry do
  @moduledoc """
  Collects a bounded, freshly revalidated Google Drive parent graph from owner metadata.

  The caller supplies the authorized metadata reader; this module neither authorizes a
  principal nor interprets materialization handles. An empty parent list is not proof
  of a root without a matching native shared-drive ID or a fresh personal root read.
  """

  alias Zaq.Contracts.Record

  @folder_mime "application/vnd.google-apps.folder"
  @fields "id,name,mimeType,parents,trashed,driveId"
  @max_parents 256
  @max_links 256
  @max_nodes 1_000
  @revision_domain "google-drive-ancestry/v1"

  @doc "Returns scoped native metadata only when the complete graph survives a final owner re-read."
  @spec resolve(pos_integer() | String.t(), Record.t(), (map() -> term())) ::
          {:ok, map()} | {:error, :hierarchy_unavailable | :hierarchy_limit}
  def resolve(config_id, %Record{} = target_record, fetch_fn) when is_function(fetch_fn, 1) do
    with {:ok, scope} <- canonical_config(config_id),
         {:ok, target} <- inspect_record(target_record),
         state = %{nodes: %{}, alias: nil, drive_id: target.drive_id, fetch: fetch_fn},
         {:ok, state} <- visit(target, state, MapSet.new(), 0),
         :ok <- validate_longest_path(target.id, state.nodes),
         {:ok, %Record{} = current_record} <- revalidate(state, target.id) do
      nodes = state.nodes |> Map.values() |> Enum.sort_by(& &1.id)

      revision =
        fingerprint([
          @revision_domain,
          "graph",
          scope,
          target.id,
          Enum.map(nodes, &security_facts/1)
        ])

      output = Enum.map(nodes, &public_node(&1, scope))

      {:ok,
       %{
         resource: %{provider: "google_drive", config_id: scope, provider_record_id: target.id},
         record: %Record{
           current_record
           | attributes: Map.put(current_record.attributes, "parent_revision", revision),
             parent_ids: target.parents,
             parent_id: List.first(target.parents)
         },
         nodes: output,
         parent_revision: revision
       }}
    end
  end

  def resolve(_, _, _), do: {:error, :hierarchy_unavailable}

  defp canonical_config(value) when is_integer(value) and value > 0,
    do: {:ok, Integer.to_string(value)}

  defp canonical_config(value) when is_binary(value) do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, value),
      do: {:ok, value},
      else: {:error, :hierarchy_unavailable}
  end

  defp canonical_config(_), do: {:error, :hierarchy_unavailable}

  defp native_id?(value),
    do:
      is_binary(value) and byte_size(value) in 1..2048 and String.valid?(value) and
        not String.contains?(value, <<0>>)

  defp inspect_record(%Record{
         id: id,
         kind: kind,
         mime_type: mime,
         parent_ids: parents,
         attributes: attributes,
         raw: raw
       })
       when kind in [:file, :folder] and is_map(raw) and is_list(parents) and is_map(attributes) do
    raw_id = Map.get(raw, :file_id)
    raw_mime = Map.get(raw, :mime_type)
    raw_parents = Map.get(raw, :parents)
    drive_id = Map.get(raw, :drive_id)
    trashed = Map.get(raw, :trashed?)

    with true <- valid_identity?(id, raw_id),
         true <- valid_kind?(kind, mime, raw_mime),
         true <- valid_security?(trashed, drive_id),
         :ok <- enforce_parent_limit(parents),
         true <- valid_parents?(parents, raw_parents, id) do
      {:ok,
       %{
         id: id,
         kind: Atom.to_string(kind),
         parents: Enum.sort(parents),
         drive_id: drive_id,
         root: false
       }}
    else
      false -> unavailable()
      {:error, _} = error -> error
    end
  end

  defp inspect_record(_), do: unavailable()

  defp enforce_parent_limit(parents) when length(parents) > @max_parents,
    do: {:error, :hierarchy_limit}

  defp enforce_parent_limit(_), do: :ok

  defp valid_identity?(id, raw_id), do: native_id?(id) and raw_id == id

  defp valid_kind?(kind, mime, raw_mime) do
    is_binary(mime) and mime != "" and mime == raw_mime and
      kind == if(mime == @folder_mime, do: :folder, else: :file)
  end

  defp valid_security?(trashed, drive_id),
    do: trashed == false and (is_nil(drive_id) or native_id?(drive_id))

  defp valid_parents?(parents, raw_parents, id) do
    raw_parents == parents and Enum.all?(parents, &native_id?/1) and
      length(Enum.uniq(parents)) == length(parents) and id not in parents
  end

  defp visit(fact, state, visiting, links) do
    cond do
      links > @max_links ->
        {:error, :hierarchy_limit}

      MapSet.member?(visiting, fact.id) ->
        unavailable()

      Map.has_key?(state.nodes, fact.id) ->
        if %{fact | root: state.nodes[fact.id].root} == state.nodes[fact.id],
          do: {:ok, state},
          else: unavailable()

      map_size(state.nodes) >= @max_nodes ->
        {:error, :hierarchy_limit}

      fact.drive_id != state.drive_id ->
        unavailable()

      true ->
        visit_new(fact, state, MapSet.put(visiting, fact.id), links)
    end
  end

  defp visit_new(%{parents: []} = fact, state, _visiting, _links) do
    with {:ok, state} <- certify_root(fact, state) do
      {:ok, put_in(state.nodes[fact.id], %{fact | root: true})}
    end
  end

  defp visit_new(fact, state, visiting, links) do
    state = put_in(state.nodes[fact.id], fact)

    Enum.reduce_while(fact.parents, {:ok, state}, fn parent_id, {:ok, current} ->
      with :ok <- check_next_link(links, parent_id, current),
           {:ok, parent_fact} <- parent_fact(current, parent_id),
           true <- parent_fact.id == parent_id and parent_fact.kind == "folder",
           {:ok, next} <- visit(parent_fact, current, visiting, links + 1) do
        {:cont, {:ok, next}}
      else
        false -> {:halt, unavailable()}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp parent_fact(state, parent_id) do
    case Map.fetch(state.nodes, parent_id) do
      {:ok, fact} ->
        {:ok, fact}

      :error ->
        with {:ok, record} <- read_record(state.fetch, parent_id) do
          inspect_record(record)
        end
    end
  end

  defp check_next_link(links, parent_id, state) do
    if links >= @max_links or
         (map_size(state.nodes) >= @max_nodes and not Map.has_key?(state.nodes, parent_id)),
       do: {:error, :hierarchy_limit},
       else: :ok
  end

  defp certify_root(%{kind: "folder", id: id, drive_id: id}, state), do: {:ok, state}

  defp certify_root(%{kind: "folder", drive_id: nil, id: id}, %{alias: nil} = state) do
    with {:ok, record} <- read_record(state.fetch, "root"),
         {:ok, root} <- inspect_record(record),
         true <-
           root.id == id and root.kind == "folder" and root.parents == [] and
             is_nil(root.drive_id) and id != "root" do
      {:ok, %{state | alias: root}}
    else
      false -> unavailable()
      {:error, _} = error -> error
    end
  end

  defp certify_root(%{kind: "folder", id: id}, %{alias: %{id: id}} = state), do: {:ok, state}
  defp certify_root(_, _), do: unavailable()

  defp read_record(fetch_fn, file_id) do
    case fetch_fn.(%{"file_id" => file_id, "fields" => @fields, "supports_all_drives" => true}) do
      {:ok, %{record: %Record{} = record}} -> {:ok, record}
      _ -> unavailable()
    end
  end

  defp revalidate(state, target_id) do
    with :ok <- revalidate_alias(state),
         {:ok, final} <- revalidate_nodes(state) do
      {:ok, Map.fetch!(final, target_id)}
    end
  end

  defp revalidate_alias(%{alias: nil}), do: :ok

  defp revalidate_alias(%{alias: initial, fetch: fetch}) do
    with {:ok, record} <- read_record(fetch, "root"),
         {:ok, current} <- inspect_record(record),
         true <- current == initial do
      :ok
    else
      false -> unavailable()
      {:error, _} = error -> error
    end
  end

  defp revalidate_nodes(state) do
    state.nodes
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, final} ->
      with {:ok, record} <- read_record(state.fetch, id),
           {:ok, current} <- inspect_record(record),
           true <- current.id == id and current.drive_id == state.drive_id,
           {:ok, root_state} <- root_status(current, state),
           true <- %{current | root: root_state} == state.nodes[id] do
        {:cont, {:ok, Map.put(final, id, record)}}
      else
        false -> {:halt, unavailable()}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp root_status(%{parents: []} = fact, state) do
    case certify_root(fact, state) do
      {:ok, _} -> {:ok, true}
      error -> error
    end
  end

  defp root_status(_, _), do: {:ok, false}

  defp validate_longest_path(target_id, nodes) do
    case node_height(target_id, nodes, %{}) do
      {:ok, _, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp node_height(id, nodes, heights) do
    case Map.fetch(heights, id) do
      {:ok, height} -> {:ok, height, heights}
      :error -> measure_height(Map.fetch!(nodes, id), nodes, heights)
    end
  end

  defp measure_height(%{id: id, parents: parents}, nodes, heights) do
    Enum.reduce_while(parents, {:ok, 0, heights}, fn parent_id, {:ok, longest, memo} ->
      case node_height(parent_id, nodes, memo) do
        {:ok, parent_height, next_memo} when parent_height < @max_links ->
          {:cont, {:ok, max(longest, parent_height + 1), next_memo}}

        {:ok, _, _} ->
          {:halt, {:error, :hierarchy_limit}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, height, memo} -> {:ok, height, Map.put(memo, id, height)}
      error -> error
    end
  end

  defp security_facts(fact), do: [fact.id, fact.kind, fact.parents, fact.root, fact.drive_id]

  defp public_node(fact, scope) do
    %{
      native_id: fact.id,
      kind: fact.kind,
      parent_ids: fact.parents,
      root: fact.root,
      complete: true,
      revision: fingerprint([@revision_domain, "node", scope, security_facts(fact)])
    }
  end

  defp fingerprint(facts),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(facts)) |> Base.encode16(case: :lower)

  defp unavailable, do: {:error, :hierarchy_unavailable}
end
