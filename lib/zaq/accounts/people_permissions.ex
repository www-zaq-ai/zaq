defmodule Zaq.Accounts.PeoplePermissions do
  @moduledoc """
  People capability grants and their explicit administration matrix.

  Native predicates use team IDs from loaded Person structs. External checks
  read the active Person and current team grants together. Missing identity
  always denies, including global grants.
  """
  import Ecto.Query
  alias Zaq.Accounts.{People, PeoplePermission, PeoplePermissionGrant, Person}
  alias Zaq.Contracts.ExternalPermission
  alias Zaq.Repo

  @type scope :: :everyone | {:team, pos_integer()}
  @type write_result :: {:ok, term()} | {:error, atom() | Ecto.Changeset.t()}

  @spec effective_permissions(term()) :: MapSet.t(atom())
  def effective_permissions(%Person{id: id, team_ids: teams, __meta__: %{state: :loaded}})
      when is_integer(id) and id > 0 and is_list(teams) do
    native_definitions()
    |> effective_keys(teams)
    |> Enum.reduce(MapSet.new(), fn key, permissions ->
      case PeoplePermissionGrant.cast_permission(key) do
        {:ok, permission} -> MapSet.put(permissions, permission)
        {:error, :invalid_permission} -> permissions
      end
    end)
  end

  def effective_permissions(_), do: MapSet.new()

  @doc """
  Checks raw membership for one permission or ALL permissions in a nonempty list.

  Accepts known atoms and exact storage strings, with duplicates and order ignored.
  Empty lists and invalid inputs deny. Valid requirements resolve effective grants
  once; no implicit prerequisites are added. Each caller declares its requirements.
  """
  @spec allowed?(term(), term()) :: boolean()
  def allowed?(person, permission_or_permissions) do
    case cast_requirements(permission_or_permissions) do
      {:ok, required} -> MapSet.subset?(required, effective_permissions(person))
      {:error, _} -> false
    end
  end

  defp cast_requirements([_ | _] = permissions),
    do: cast_requirements(permissions, MapSet.new())

  defp cast_requirements(permission) do
    with {:ok, permission} <- PeoplePermissionGrant.cast_permission(permission) do
      {:ok, MapSet.new([permission])}
    end
  end

  defp cast_requirements([], required), do: {:ok, required}

  defp cast_requirements([permission | rest], required) do
    with {:ok, permission} <- PeoplePermissionGrant.cast_permission(permission) do
      cast_requirements(rest, MapSet.put(required, permission))
    end
  end

  defp cast_requirements(_, _), do: {:error, :invalid_permission}

  @spec list_grants() :: [PeoplePermissionGrant.t()]
  def list_grants, do: explicit_grants(native_definitions())

  @doc "Atomically inserts or returns the existing grant, preserving its ID and timestamps."
  @spec grant(scope(), term()) :: write_result()
  def grant(scope, permission) do
    with {:ok, _, scope_id} <- cast_scope(scope),
         {:ok, permission} <- PeoplePermissionGrant.cast_permission(permission) do
      native_definitions()
      |> where([d], d.key == ^Atom.to_string(permission))
      |> grant_definition(scope_id)
    end
  end

  @doc "Deletes only the explicit scope grant; repeated revocations succeed."
  @spec revoke(scope(), term()) :: write_result()
  def revoke(scope, permission) do
    with {:ok, _, scope_id} <- cast_scope(scope),
         {:ok, permission} <- PeoplePermissionGrant.cast_permission(permission) do
      native_definitions()
      |> where([d], d.key == ^Atom.to_string(permission))
      |> revoke_definition(scope_id)
    end
  end

  @doc "Rows are ordered capabilities; columns are Everyone then teams by name. Cells are explicit, not inherited."
  @spec permissions_matrix() :: %{scopes: [map()], rows: [map()]}
  def permissions_matrix do
    everyone = People.everyone_team()

    scopes = [
      %{scope: :everyone, label: everyone.name}
      | People.list_teams()
        |> Enum.reject(&(&1.id == everyone.id))
        |> Enum.map(&%{scope: {:team, &1.id}, label: &1.name})
    ]

    grants = list_grants()

    rows =
      Enum.map(PeoplePermissionGrant.permissions(), fn metadata ->
        explicit =
          grants
          |> Enum.filter(&(&1.permission == Atom.to_string(metadata.permission)))
          |> MapSet.new(fn %{scope_id: id} -> permission_scope(id, everyone.id) end)

        Map.put(metadata, :grants, explicit)
      end)

    %{scopes: scopes, rows: rows}
  end

  @doc "Extends the native matrix with explicit Gateway rows and current live availability."
  def permissions_matrix(available_keys) do
    matrix = permissions_matrix()
    everyone = People.everyone_team()
    grants = Enum.group_by(list_external_grants(), & &1.permission_id)

    rows =
      Enum.map(list_external_definitions(), fn definition ->
        explicit =
          grants
          |> Map.get(definition.id, [])
          |> MapSet.new(fn %{scope_id: id} -> permission_scope(id, everyone.id) end)

        %{
          permission: {:definition, definition.id},
          source: :gateway,
          label: definition.label,
          description: definition.description,
          category: definition.category,
          available: definition.available and MapSet.member?(available_keys, definition.key),
          grants: explicit
        }
      end)

    %{matrix | rows: matrix.rows ++ rows}
  end

  @doc "Replaces the trusted Gateway namespace, retiring omitted definitions and their grants atomically."
  def replace_external_definitions(definitions) when is_list(definitions) do
    with {:ok, changesets} <- external_definition_changesets(definitions) do
      Repo.transact(fn -> replace_external_snapshot(changesets) end)
    end
  end

  def replace_external_definitions(_), do: {:error, :invalid_permission}

  @doc "Lists persisted Gateway definitions, including unavailable definitions."
  def list_external_definitions do
    Repo.all(
      from d in gateway_definitions(),
        order_by: [d.category, d.display_order, d.key]
    )
  end

  @doc "Looks up the exact Gateway definition rather than retargeting a stale row by its key."
  def get_external_definition(id) when is_integer(id),
    do: Repo.one(from d in gateway_definitions(), where: d.id == ^id)

  @doc "Lists explicit Gateway grants, including grants of unavailable definitions."
  def list_external_grants do
    explicit_grants(gateway_definitions())
  end

  @doc "Grants an available Gateway definition by key or `{:definition, id}`."
  def grant_external(scope, permission) do
    with {:ok, definition} <- external_identity(gateway_definitions(), permission),
         {:ok, _, scope_id} <- cast_scope(scope) do
      grant_definition(definition, scope_id)
    end
  end

  @doc "Revokes only the explicit grant, including when its definition is unavailable."
  def revoke_external(scope, permission) do
    with {:ok, definition} <- external_identity(gateway_definitions(), permission),
         {:ok, _, scope_id} <- cast_scope(scope) do
      revoke_definition(definition, scope_id)
    end
  end

  @doc """
  Checks all nonempty external requirements against the current active Person
  and their Everyone/team grants. The caller must separately verify live authority.
  """
  def external_allowed?(%Person{} = person, keys), do: external_access(person, keys) == :ok
  def external_allowed?(_, _), do: false

  @doc "Returns missing required keys for an active Person, without presentation or catalog authority."
  def external_access(%Person{id: id, __meta__: %{state: :loaded}}, [_ | _] = keys)
      when is_integer(id) and id in 1..9_223_372_036_854_775_807 and length(keys) <= 16,
      do: external_access(id, keys)

  def external_access(id, [_ | _] = keys)
      when is_integer(id) and id in 1..9_223_372_036_854_775_807 and length(keys) <= 16 do
    if Enum.all?(keys, &ExternalPermission.key?/1) do
      required = Enum.uniq(keys)
      id |> external_requirements(required) |> external_decision(required)
    else
      {:error, :action_not_authorized}
    end
  end

  def external_access(_, _), do: {:error, :action_not_authorized}

  defp external_requirements(id, keys) do
    definitions = where(gateway_definitions(), [d], d.key in ^keys)

    grants =
      definitions
      |> available_grants()
      |> select([g, d, t], %{key: d.key, scope_id: g.scope_id, system_key: t.system_key})

    Repo.all(
      from p in Person,
        where: p.id == ^id and p.status == "active",
        left_join: d in subquery(definitions),
        on: true,
        left_join: g in subquery(grants),
        on: g.key == d.key and (g.system_key == "everyone" or g.scope_id in p.team_ids),
        group_by: [d.key, d.available],
        select: {d.key, d.available, count(g.scope_id) > 0}
    )
  end

  defp external_decision([], _keys), do: {:error, :action_not_authorized}

  defp external_decision(requirements, keys) do
    available = Map.new(for {key, true, granted?} <- requirements, do: {key, granted?})

    if map_size(available) == length(keys) do
      case Enum.reject(keys, &Map.fetch!(available, &1)) do
        [] -> :ok
        missing -> {:missing, missing}
      end
    else
      {:error, :permission_unavailable}
    end
  end

  defp replace_external_snapshot(changesets) do
    # A replacement with no rows to lock still has to serialize with other snapshots.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "gateway-people-permissions"
    ])

    with {:ok, saved} <- persist_external_definitions(changesets) do
      keys = Enum.map(saved, & &1.key)

      Repo.delete_all(from d in gateway_definitions(), where: d.key not in ^keys)

      {:ok, saved}
    end
  end

  defp external_definition_changesets(definitions) do
    if Enum.all?(definitions, &is_map/1) do
      keys = Enum.map(definitions, &Map.get(&1, :key))

      if Enum.uniq(keys) == keys do
        {:ok, Enum.map(definitions, &external_definition_changeset/1)}
      else
        {:error, :duplicate_permission}
      end
    else
      {:error, :invalid_permission}
    end
  end

  defp external_definition_changeset(definition) do
    attrs =
      Map.take(definition, [:key, :label, :description, :category, :display_order, :available])

    PeoplePermission.gateway_changeset(%PeoplePermission{}, attrs)
  end

  defp persist_external_definitions(changesets) do
    Enum.reduce_while(changesets, {:ok, []}, fn changeset, {:ok, saved} ->
      case Repo.insert(changeset,
             conflict_target: [:source, :key],
             on_conflict:
               {:replace,
                [:label, :description, :category, :display_order, :available, :updated_at]},
             returning: true
           ) do
        {:ok, definition} -> {:cont, {:ok, [definition | saved]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp external_identity(definitions, {:definition, id}) when is_integer(id) and id > 0 do
    {:ok, where(definitions, [d], d.id == ^id)}
  end

  defp external_identity(definitions, key) do
    if ExternalPermission.key?(key),
      do: {:ok, where(definitions, [d], d.key == ^key)},
      else: {:error, :invalid_permission}
  end

  defp native_definitions, do: from(d in PeoplePermission, where: d.source == :native)

  defp gateway_definitions, do: from(d in PeoplePermission, where: d.source == :gateway)

  defp effective_keys(definitions, teams) do
    definitions
    |> available_grants()
    |> where([g, d, t], t.system_key == "everyone" or g.scope_id in ^teams)
    |> granted_keys()
  end

  defp available_grants(definitions) do
    from g in PeoplePermissionGrant,
      join: d in subquery(definitions),
      on: d.id == g.permission_id,
      join: t in assoc(g, :scope),
      where: d.available
  end

  defp granted_keys(grants) do
    grants |> select([g, d], d.key) |> distinct(true) |> Repo.all() |> MapSet.new()
  end

  defp explicit_grants(definitions) do
    Repo.all(
      from g in PeoplePermissionGrant,
        join: d in subquery(definitions),
        on: d.id == g.permission_id,
        order_by: g.id,
        select_merge: %{permission: d.key}
    )
  end

  defp grant_definition(query, scope_id) do
    Repo.transact(fn ->
      case query |> lock("FOR SHARE") |> Repo.one() do
        %PeoplePermission{available: true} = definition -> insert_grant(definition, scope_id)
        _ -> {:error, :permission_unavailable}
      end
    end)
  end

  defp insert_grant(definition, scope_id) do
    attrs = %{scope_type: "team", scope_id: scope_id, permission_id: definition.id}

    # A no-op conflict update returns the winner without a second lookup that
    # could race a revoke.
    with {:ok, grant} <-
           %PeoplePermissionGrant{}
           |> PeoplePermissionGrant.changeset(attrs)
           |> Repo.insert(
             on_conflict: [set: [permission_id: definition.id]],
             conflict_target: [:scope_id, :permission_id],
             returning: true
           ) do
      {:ok, %{grant | permission: definition.key}}
    end
  end

  defp revoke_definition(definitions, scope_id) do
    ids = select(definitions, [d], d.id)

    {count, _} =
      Repo.delete_all(
        from g in PeoplePermissionGrant,
          where: g.scope_id == ^scope_id and g.permission_id in subquery(ids)
      )

    {:ok, count}
  end

  defp cast_scope(:everyone), do: {:ok, "team", People.everyone_team().id}
  defp cast_scope({:team, id}) when is_integer(id) and id > 0, do: {:ok, "team", id}
  defp cast_scope(_), do: {:error, :invalid_scope}

  defp permission_scope(id, id), do: :everyone
  defp permission_scope(id, _everyone_id), do: {:team, id}
end
