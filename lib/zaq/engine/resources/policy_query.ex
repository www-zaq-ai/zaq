defmodule Zaq.Engine.Resources.PolicyQuery do
  @moduledoc """
  Visibility and owner verification for policy rows in Resources.Query.

  Candidate selection is not authorization to disclose a row. A source must
  still resolve to its canonical target, and grants are rechecked after proof.
  """

  import Ecto.Query

  alias Zaq.Accounts.BOAuthorization
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Identity.{ActorNormalizer, ExecutionActor}
  alias Zaq.Ingestion.{Document, SourceBinding}
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.Repo
  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.Visibility

  @max_candidates 50
  @max_source_checks 50
  @source_types ~w(storage_entry data_source)
  @source_grant_types ~w(source_file source_folder)

  @doc "Determines which policy projection the trusted Engine caller can request."
  def audience(%{policy_bo_actor: actor}) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :view_resource_policies),
         do: {:ok, {:bo, actor}}
  end

  def audience(%{actor: actor}) do
    with {:ok, actor} <- ExecutionActor.validate(actor),
         id when is_integer(id) and id in 1..9_223_372_036_854_775_807 <-
           ActorNormalizer.person_id(actor) do
      {:ok, {:person, id}}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def audience(_), do: {:error, :unauthorized}

  @doc "Adds the administrative output fields for the separately authenticated BO path."
  def projection(descriptor, {:bo, _actor}),
    do: %{descriptor | fields: descriptor.fields ++ [:id, :clearance_level, :lock_version]}

  def projection(descriptor, {:person, _id}), do: descriptor

  @doc "Builds a candidate query without reading or verifying any policy rows."
  def candidates({:bo, _actor}), do: from(policy in ResourcePolicy, as: :policy_candidate)

  def candidates({:person, id}) do
    grants =
      from grant in Visibility.grants_query(id),
        where:
          (grant.scope == :resource and
             grant.resource_type == parent_as(:policy_candidate).resource_type and
             grant.resource_id == parent_as(:policy_candidate).resource_id) or
            (grant.scope == :resource_type and
               (grant.resource_type == parent_as(:policy_candidate).resource_type or
                  (grant.resource_type in ^@source_grant_types and
                     parent_as(:policy_candidate).resource_type in ^@source_types))),
        select: 1

    from policy in ResourcePolicy,
      as: :policy_candidate,
      where: exists(subquery(grants))
  end

  @doc "Resolves exact indexed selectors to candidate coordinates, then requires live alias proof."
  def alias_filter(filters) when is_map(filters) do
    filters = Map.new(filters, fn {key, value} -> {to_string(key), value} end)

    if Enum.all?(filters, fn {_key, value} -> is_binary(value) end),
      do: canonical_filter(filters),
      else: {:error, :invalid_filters}
  end

  def alias_filter(nil), do: {:ok, %{}, nil}

  defp canonical_filter(%{"resource_type" => "document", "resource_id" => id} = filters) do
    with {:ok, id} <- policy_id(id),
         %Document{} = document <- Repo.get(Document, id),
         {:ok, %{resource: {type, resource_id}}} <- SourceBinding.from_document(document) do
      {:ok, %{filters | "resource_type" => type, "resource_id" => resource_id}, id}
    else
      _ -> :unresolved
    end
  end

  defp canonical_filter(%{"resource_type" => "document"}), do: :unresolved
  defp canonical_filter(filters), do: {:ok, filters, nil}

  @doc "Accepts a positive scalar policy or document ID without cross-type casts."
  def policy_id(id) when is_integer(id) and id in 1..9_223_372_036_854_775_807, do: {:ok, id}

  def policy_id(id) when is_binary(id) and byte_size(id) in 1..19 do
    case Integer.parse(id) do
      {value, ""} when value in 1..9_223_372_036_854_775_807 -> {:ok, value}
      _ -> :error
    end
  end

  def policy_id(_), do: :error

  @doc "Verifies a bounded snapshot before the caller derives a count or page."
  def verified_rows(query, audience, alias_id) do
    rows = Repo.all(limit(query, ^(@max_candidates + 1)))

    if length(rows) > @max_candidates do
      {:error, :policy_query_scope_too_broad}
    else
      with {:ok, verified} <- verify_candidates(rows, alias_id) do
        visible_rows(verified, audience)
      end
    end
  end

  defp verify_candidates(rows, alias_id) do
    disk_configs = disk_routes(rows, alias_id)

    Enum.reduce_while(rows, {:ok, [], @max_source_checks}, fn row, {:ok, verified, remaining} ->
      case verify_candidate(row, alias_id, disk_configs, remaining) do
        {:ok, target, remaining} -> {:cont, {:ok, [{row, target} | verified], remaining}}
        {:absent, remaining} -> {:cont, {:ok, verified, remaining}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified, _remaining} -> {:ok, Enum.reverse(verified)}
      error -> error
    end
  end

  defp disk_routes(rows, nil) do
    if Enum.any?(rows, &(&1.resource_type == "storage_entry")) do
      Repo.all(
        from config in ChannelConfig,
          where:
            config.provider == "disk" and config.kind == "data_source" and config.enabled and
              is_nil(config.archived_at),
          select: config.id,
          order_by: config.id,
          limit: ^(@max_source_checks + 1)
      )
    else
      []
    end
  end

  defp disk_routes(_rows, _alias_id), do: []

  defp verify_candidate(row, alias_id, _disk_configs, remaining) when is_integer(alias_id) do
    input = %{resource_type: "document", resource_id: Integer.to_string(alias_id)}
    verify_source(input, {row.resource_type, row.resource_id}, remaining)
  end

  defp verify_candidate(
         %{resource_type: "storage_entry", resource_id: id},
         nil,
         configs,
         remaining
       ),
       do: verify_disk(id, configs, remaining)

  defp verify_candidate(%{resource_type: "data_source", resource_id: id}, nil, _, remaining) do
    verify_source(
      %{resource_type: "data_source", resource_id: id},
      {"data_source", id},
      remaining
    )
  end

  defp verify_candidate(row, nil, _, remaining) do
    input = %{resource_type: row.resource_type, resource_id: row.resource_id}
    verify_target(input, {row.resource_type, row.resource_id}, remaining)
  end

  defp verify_disk(_id, [], remaining), do: {:absent, remaining}

  defp verify_disk(id, [config | rest], remaining) do
    input = %{resource_type: "storage_entry", resource_id: id, disk_config_id: config}

    case verify_source(input, {"storage_entry", id}, remaining) do
      {:absent, remaining} -> verify_disk(id, rest, remaining)
      result -> result
    end
  end

  defp verify_source(_input, _expected, 0), do: {:error, :policy_query_scope_too_broad}

  defp verify_source(input, expected, remaining),
    do: verify_target(input, expected, remaining - 1)

  defp verify_target(input, expected, remaining) do
    case ResourcePolicies.verify_visibility_target(input) do
      {:ok, {^expected, _type} = verified} -> {:ok, verified, remaining}
      {:ok, _changed} -> {:absent, remaining}
      {:error, :unresolved_source} when input.resource_type == "document" -> {:absent, remaining}
      {:error, reason} -> verification_failure(reason, remaining)
    end
  end

  defp verification_failure(reason, remaining)
       when reason in [:not_found, :invalid_resource, :unsupported_resource],
       do: {:absent, remaining}

  defp verification_failure({reason, _details}, remaining)
       when reason in [:channel_disabled, :channel_not_configured],
       do: {:absent, remaining}

  defp verification_failure(_reason, _remaining), do: {:error, :policy_query_unavailable}

  defp visible_rows(verified, {:bo, actor}) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :view_resource_policies),
         do: {:ok, Enum.map(verified, &elem(&1, 0))}
  end

  defp visible_rows(verified, {:person, id}) do
    permitted = Visibility.allowed_targets(id, Enum.map(verified, &elem(&1, 1)))
    {:ok, for({row, target} <- verified, target in permitted, do: row)}
  end
end
