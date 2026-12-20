defmodule Zaq.Engine.DataSources.ResourceCatalog do
  @moduledoc """
  Local projection of last-known source resource facts. These rows are not current
  authorization: source decisions must refresh with the owner. Unknown, incomplete,
  stale or tombstoned facts never imply default-zero permissions. Timestamps are not
  evidence of source authority. Channels owns proof of ancestry and source roots.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Repo

  @primary_key false
  @max_batch 1000
  @fields [:native_id, :kind, :parent_ids, :root, :complete, :revision, :deleted_at]
  @required [:native_id, :kind, :root, :complete, :revision]

  schema "data_source_resources" do
    field :provider, :string, primary_key: true
    belongs_to :config, ChannelConfig, primary_key: true
    field :native_id, :string, primary_key: true
    field :kind, :string
    field :parent_ids, {:array, :string}
    field :root, :boolean, default: false
    field :complete, :boolean, default: false
    field :revision, :string
    field :deleted_at, :utc_datetime
    timestamps(type: :utc_datetime)
  end

  @doc """
  Atomically replaces last-known metadata for each scoped native ID. Requires
  explicit trusted `skip_permissions: true`; this is not a source permission check.
  Accepts at most 1000 nodes per call; duplicates with identical facts deduplicate.
  """
  @spec upsert_nodes(String.t(), pos_integer() | String.t(), [map()], keyword()) ::
          {:ok, [t()]} | {:error, term()}
  def upsert_nodes(provider, config_id, nodes, opts \\ []) do
    with :ok <- trusted?(opts),
         {:ok, scope} <- scope(provider, config_id),
         {:ok, nodes} <- validate_nodes(nodes, scope) do
      persist(scope, nodes)
    end
  end

  @doc """
  Returns matching last-known rows in native ID order; missing rows are not
  fabricated. Requires an enabled, non-archived matching data-source configuration
  even for reads, so archived or disabled scopes fail closed.
  """
  @spec lookup_nodes(String.t(), pos_integer() | String.t(), [String.t()], keyword()) ::
          {:ok, [t()]} | {:error, term()}
  def lookup_nodes(provider, config_id, native_ids, opts \\ []) do
    with :ok <- trusted?(opts),
         {:ok, scope} <- scope(provider, config_id),
         {:ok, ids} <- validate_ids(native_ids),
         :ok <- active_config?(scope) do
      {:ok, fetch(scope, ids)}
    end
  end

  @doc """
  Invalidates known nodes for the exact connector. A removal records a tombstone;
  other observations leave an existing tombstone intact until a fresh owner proof.
  The change map contains native IDs and booleans indicating removal.
  """
  @spec invalidate_nodes(String.t(), pos_integer() | String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def invalidate_nodes(provider, config_id, changes, opts) do
    with :ok <- trusted?(opts),
         {:ok, scope} <- scope(provider, config_id),
         :ok <- validate_observations(changes) do
      invalidate_known_nodes(scope, changes)
    end
  end

  defp validate_observations(changes) when is_map(changes) do
    if Enum.all?(changes, fn {id, removed?} ->
         valid_text(id, 2048) == :ok and is_boolean(removed?)
       end),
       do: :ok,
       else: {:error, :invalid_resource_changes}
  end

  defp validate_observations(_changes), do: {:error, :invalid_resource_changes}

  defp invalidate_known_nodes(_scope, changes) when map_size(changes) == 0, do: :ok

  defp invalidate_known_nodes(scope, changes) do
    timestamp = DateTime.utc_now(:second)

    Repo.transaction(fn ->
      case active_config?(scope, true) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      changes
      |> Map.keys()
      |> Enum.sort()
      |> Enum.chunk_every(@max_batch)
      |> Enum.each(fn ids ->
        rows = Repo.all(from r in nodes_query(scope, ids), lock: "FOR UPDATE")
        Enum.each(rows, &invalidate_node!(&1, changes, timestamp))
      end)
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  rescue
    error in [Ecto.ConstraintError, Postgrex.Error] -> {:error, error}
  end

  defp invalidate_node!(row, changes, timestamp) do
    deleted_at = row.deleted_at || if(Map.fetch!(changes, row.native_id), do: timestamp)

    case row |> change(complete: false, deleted_at: deleted_at) |> Repo.update() do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @type t :: %__MODULE__{}

  defp trusted?(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.get(opts, :skip_permissions) === true,
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp trusted?(_), do: {:error, :unauthorized}

  defp scope(provider, id) when is_binary(provider) do
    with :ok <- valid_text(provider, 255),
         false <- String.contains?(provider, "/"),
         {:ok, id} <- config_id(id) do
      {:ok, {provider, id}}
    else
      _ -> {:error, :invalid_scope}
    end
  end

  defp scope(_, _), do: {:error, :invalid_scope}

  defp config_id(id) when is_integer(id) and id > 0, do: {:ok, id}

  defp config_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} when number > 0 ->
        if Integer.to_string(number) == id, do: {:ok, number}, else: {:error, :invalid_config_id}

      _ ->
        {:error, :invalid_config_id}
    end
  end

  defp config_id(_), do: {:error, :invalid_config_id}

  defp valid_text(text, max) when is_binary(text) do
    if byte_size(text) in 1..max and String.valid?(text) and not String.contains?(text, <<0>>),
      do: :ok,
      else: {:error, :invalid_text}
  end

  defp valid_text(_, _), do: {:error, :invalid_text}

  defp validate_ids(ids) when is_list(ids) and length(ids) in 1..@max_batch do
    if Enum.all?(ids, &(valid_text(&1, 2048) == :ok)),
      do: {:ok, Enum.uniq(ids)},
      else: {:error, :invalid_native_ids}
  end

  defp validate_ids(_), do: {:error, :invalid_native_ids}

  defp validate_nodes(nodes, {provider, config_id})
       when is_list(nodes) and length(nodes) in 1..@max_batch do
    Enum.reduce_while(nodes, {:ok, %{}}, &collect_node(&1, &2, provider, config_id))
    |> case do
      {:ok, seen} ->
        {:ok,
         seen
         |> Enum.sort_by(fn {id, _} -> id end)
         |> Enum.map(fn {_id, {_facts, changeset}} -> changeset end)}

      error ->
        error
    end
  end

  defp validate_nodes(_, _), do: {:error, :invalid_nodes}

  defp collect_node(node, {:ok, seen}, provider, config_id) do
    case validate_node(node, provider, config_id) do
      {:ok, changeset} -> collect_fact(seen, changeset)
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp collect_fact(seen, changeset) do
    facts = Map.take(apply_changes(changeset), @fields)

    case Map.fetch(seen, facts.native_id) do
      :error -> {:cont, {:ok, Map.put(seen, facts.native_id, {facts, changeset})}}
      {:ok, {^facts, _}} -> {:cont, {:ok, seen}}
      {:ok, _} -> {:halt, {:error, :contradictory_nodes}}
    end
  end

  defp validate_node(node, provider, config_id) when is_map(node) do
    if Enum.all?(Map.keys(node), &(&1 in @fields)) and
         Enum.all?(@required ++ [:parent_ids], &Map.has_key?(node, &1)) and
         valid_node_types?(node) do
      changeset =
        %__MODULE__{}
        |> cast(node, @fields, empty_values: [])
        |> put_change(:provider, provider)
        |> put_change(:config_id, config_id)
        |> validate_required([:kind, :root, :complete])
        |> validate_inclusion(:kind, ~w(file folder))
        |> validate_shape()

      if changeset.valid?, do: {:ok, changeset}, else: {:error, changeset}
    else
      {:error, :unknown_node_fields}
    end
  end

  defp validate_node(_, _, _), do: {:error, :invalid_node}

  defp valid_node_types?(node) do
    valid_text(node.native_id, 2048) == :ok and
      valid_text(node.revision, 1024) == :ok and
      is_binary(node.kind) and
      is_boolean(node.root) and
      is_boolean(node.complete) and
      valid_parent_types?(node.parent_ids) and
      valid_deleted_type?(Map.get(node, :deleted_at))
  end

  defp valid_parent_types?(nil), do: true

  defp valid_parent_types?(parents) when is_list(parents),
    do: Enum.all?(parents, &(valid_text(&1, 2048) == :ok))

  defp valid_parent_types?(_), do: false

  defp valid_deleted_type?(nil), do: true
  defp valid_deleted_type?(%DateTime{time_zone: "Etc/UTC"}), do: true
  defp valid_deleted_type?(_), do: false

  defp validate_shape(changeset) do
    id = get_field(changeset, :native_id)
    revision = get_field(changeset, :revision)
    parents = get_field(changeset, :parent_ids)
    root = get_field(changeset, :root)
    complete = get_field(changeset, :complete)

    changeset
    |> check_text(:native_id, id, 2048)
    |> check_text(:revision, revision, 1024)
    |> check_parents(parents)
    |> require_shape(root, complete, parents)
  end

  defp check_text(changeset, field, text, max) do
    if valid_text(text, max) == :ok,
      do: changeset,
      else: add_error(changeset, field, "invalid text")
  end

  defp check_parents(changeset, nil), do: changeset

  defp check_parents(changeset, parents) when is_list(parents) do
    if length(parents) <= 256 and length(parents) == length(Enum.uniq(parents)) and
         Enum.all?(parents, &(valid_text(&1, 2048) == :ok)),
       do: changeset,
       else: add_error(changeset, :parent_ids, "invalid direct parents")
  end

  defp check_parents(changeset, _),
    do: add_error(changeset, :parent_ids, "invalid direct parents")

  defp require_shape(changeset, root, complete, parents) do
    if valid_shape?(
         root,
         complete,
         parents,
         get_field(changeset, :kind),
         get_field(changeset, :deleted_at)
       ),
       do: changeset,
       else: add_error(changeset, :parent_ids, "contradictory resource facts")
  end

  defp valid_shape?(root, complete, parents, kind, deleted_at) do
    valid_root?(root, parents, kind) and
      valid_complete?(complete, root, parents) and
      (root == true or parents != []) and
      (is_nil(deleted_at) or complete != true)
  end

  defp valid_root?(false, _parents, _kind), do: true
  defp valid_root?(true, [], "folder"), do: true
  defp valid_root?(_, _, _), do: false

  defp valid_complete?(false, _root, _parents), do: true
  defp valid_complete?(true, _root, nil), do: false
  defp valid_complete?(true, false, []), do: false
  defp valid_complete?(true, _root, parents), do: is_list(parents)
  defp valid_complete?(_, _, _), do: false

  defp active_config?({provider, config_id}, lock \\ false) do
    query =
      from c in ChannelConfig,
        where:
          c.id == ^config_id and c.provider == ^provider and c.kind == "data_source" and
            c.enabled == true and is_nil(c.archived_at),
        select: c.id

    query = if lock, do: from(c in query, lock: "FOR SHARE"), else: query
    if Repo.one(query), do: :ok, else: {:error, :invalid_config}
  end

  defp persist(scope, nodes) do
    Repo.transaction(fn ->
      case active_config?(scope, true) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      Enum.each(nodes, &insert_node!/1)

      fetch(scope, Enum.map(nodes, &get_field(&1, :native_id)))
    end)
  rescue
    error in [Ecto.ConstraintError, Postgrex.Error] -> {:error, error}
  end

  defp insert_node!(changeset) do
    metadata =
      Map.take(apply_changes(changeset), [
        :kind,
        :parent_ids,
        :root,
        :complete,
        :revision,
        :deleted_at
      ])

    changes =
      Map.to_list(metadata) ++ [updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]

    case Repo.insert(changeset,
           on_conflict: [set: changes],
           conflict_target: [:provider, :config_id, :native_id]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp fetch(scope, ids), do: Repo.all(nodes_query(scope, ids))

  defp nodes_query({provider, config_id}, ids) do
    from(r in __MODULE__,
      where: r.provider == ^provider and r.config_id == ^config_id and r.native_id in ^ids,
      order_by: r.native_id
    )
  end
end
