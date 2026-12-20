defmodule Zaq.Engine.Actions.ResourcePolicies.Contract do
  @moduledoc false

  alias Zaq.Permissions.ResourcePolicy

  @levels [:classification_level, :clearance_level]
  @known_errors [
    :unauthorized,
    :invalid_request,
    :invalid_resource,
    :not_found,
    :already_exists,
    :conflict,
    :unsupported_clearance,
    :source_route_required,
    :unresolved_source,
    :invalid_confidentiality_defaults,
    :resource_policies_unavailable
  ]

  def targets, do: Zoi.array(target()) |> Zoi.min(1) |> Zoi.max(50)

  def target do
    Zoi.object(
      %{
        resource_type: Zoi.string() |> Zoi.min(1) |> Zoi.max(64),
        resource_id: Zoi.string() |> Zoi.min(1) |> Zoi.max(2337),
        disk_config_id: version(1) |> Zoi.optional()
      },
      unrecognized_keys: :error
    )
  end

  def coordinate do
    Zoi.object(%{resource_type: Zoi.string(), resource_id: Zoi.string()})
  end

  def policy do
    Zoi.object(%{
      id: version(1),
      lock_version: version(1),
      classification_level: level() |> Zoi.nullable(),
      clearance_level: level() |> Zoi.nullable()
    })
  end

  def level, do: Zoi.integer() |> Zoi.min(0) |> Zoi.max(2_147_483_647)
  def version(min), do: Zoi.integer() |> Zoi.min(min) |> Zoi.max(9_223_372_036_854_775_807)

  def defaults do
    Zoi.object(%{classification_level: level(), clearance_level: level(), version: version(0)})
  end

  def visibility_scope do
    Zoi.union([
      Zoi.object(%{kind: Zoi.literal("resource"), target: target()}, unrecognized_keys: :error),
      Zoi.object(
        %{kind: Zoi.literal("resource_type"), resource_type: Zoi.string() |> Zoi.max(64)},
        unrecognized_keys: :error
      )
    ])
  end

  def visibility_recipient do
    Zoi.object(%{kind: Zoi.enum(["person", "team"]), id: version(1)}, unrecognized_keys: :error)
  end

  def visibility_grant do
    Zoi.object(%{
      id: version(1),
      scope: Zoi.enum(["resource", "resource_type"]),
      resource_type: Zoi.string(),
      resource_id: Zoi.string() |> Zoi.nullable(),
      recipient: visibility_recipient()
    })
  end

  def to_visibility_grant(grant) do
    recipient =
      if grant.person_id,
        do: %{kind: "person", id: grant.person_id},
        else: %{kind: "team", id: grant.team_id}

    grant
    |> Map.take([:id, :resource_type, :resource_id])
    |> Map.merge(%{scope: Atom.to_string(grant.scope), recipient: recipient})
  end

  def override_fields do
    Map.new(@levels, &{&1, level() |> Zoi.nullable() |> Zoi.optional()})
  end

  def overrides(params), do: Map.take(params, @levels)

  def to_policy(%ResourcePolicy{} = policy),
    do: Map.take(policy, [:id, :lock_version | @levels])

  def to_policy(nil), do: nil

  def to_entry({{type, id}, policy}),
    do: %{target: %{resource_type: type, resource_id: id}, policy: to_policy(policy)}

  def mutation_result({:ok, policy}) do
    {:ok, to_entry({{policy.resource_type, policy.resource_id}, policy})}
  end

  def mutation_result({:error, reason}), do: error(reason)

  def error(reason) when reason in @known_errors, do: {:error, reason}

  def error(%Jido.Action.Error.ExecutionFailureError{details: %{reason: reason}})
      when reason in @known_errors,
      do: {:error, reason}

  def error(%Jido.Action.Error.InvalidInputError{}), do: {:error, :invalid_request}
  def error(%Ecto.Changeset{}), do: {:error, :invalid_request}
  def error({:policy_database_error, _}), do: {:error, :resource_policies_unavailable}

  def error(reason)
      when reason in [
             :invalid_source_identity,
             :invalid_source_proof,
             :invalid_source_provenance,
             :hierarchy_unavailable,
             :hierarchy_limit,
             :unsupported
           ],
      do: {:error, :unresolved_source}

  def error(_), do: {:error, :resource_policies_unavailable}
end
