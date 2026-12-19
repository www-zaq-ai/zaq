defmodule Zaq.ResourcePolicies.Resolver do
  @moduledoc """
  Internal effective confidentiality levels for People and Teams.

  Each field resolves independently to the maximum of a Person's own contribution
  and their current persisted Teams. A missing override inherits that subject's
  current system default; explicit zero remains an override. Teams have no nested
  inheritance, and synthetic Everyone membership is not added.

  Reads are batched within each call, with no cross-request cache. Person aliases
  resolve through Accounts.People to the surviving identity. Confirmed missing
  membership Teams are ignored; repository failures propagate instead of becoming
  missing subjects or default levels.

  Results are internal security data, not permission grants or public policy
  records. Per-field sources contain canonical contributor coordinates only, never
  names. Callers must authorize source visibility before exposing this provenance.
  Resolution does not activate deployment readiness or policy administration.
  """

  import Ecto.Query

  alias Zaq.Accounts.{People, Team}
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.Repo
  alias Zaq.ResourcePolicies.ResourceRef
  alias Zaq.System, as: SystemConfig

  @type result :: %{
          resource: ResourceRef.t(),
          classification_level: non_neg_integer(),
          clearance_level: non_neg_integer(),
          sources: %{
            classification_level: [ResourceRef.t()],
            clearance_level: [ResourceRef.t()]
          }
        }
  @type resolution_error ::
          :invalid_resource
          | :unsupported_resource
          | :unresolved_source
          | :not_found
          | :invalid_confidentiality_defaults

  @doc "Resolves one Person or Team using its current canonical persisted state."
  @spec resolve(term()) :: {:ok, result()} | {:error, resolution_error()}
  def resolve(resource) do
    with {:ok, ref} <- normalize_ref(resource),
         {:ok, results} <- resolve_many([ref]) do
      {:ok, Map.fetch!(results, ref)}
    end
  end

  @doc """
  Resolves People and Teams in shared reads, keyed by normalized requested coordinates.

  A merged Person's requested coordinate maps to the survivor's result. Duplicate
  coordinates are resolved once. Any missing requested subject fails the batch;
  a deleted membership Team is not a requested subject and contributes nothing.
  Empty batches return an empty map without reading defaults or subjects.
  """
  @spec resolve_many([term()]) ::
          {:ok, %{ResourceRef.t() => result()}} | {:error, resolution_error()}
  def resolve_many([]), do: {:ok, %{}}

  def resolve_many(resources) when is_list(resources) do
    with {:ok, refs} <- normalize_refs(resources),
         {:ok, people, teams} <- load_subjects(refs),
         {:ok, defaults} <- SystemConfig.get_confidentiality_defaults() do
      policies = load_policies(people, teams)

      results =
        Map.new(refs, fn ref ->
          {canonical, contributors} = contributors(ref, people, teams)
          {ref, effective_levels(canonical, contributors, policies, defaults)}
        end)

      {:ok, results}
    end
  end

  def resolve_many(_), do: {:error, :invalid_resource}

  defp normalize_ref(resource) do
    case ResourceRef.new(resource) do
      {:ok, {type, _id} = ref} when type in ["person", "team"] -> {:ok, ref}
      {:ok, _ref} -> {:error, :unsupported_resource}
      {:error, _} = error -> error
    end
  end

  defp normalize_refs(resources) do
    Enum.reduce_while(resources, {:ok, []}, fn resource, {:ok, refs} ->
      case normalize_ref(resource) do
        {:ok, ref} -> {:cont, {:ok, [ref | refs]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, refs} -> {:ok, Enum.uniq(refs)}
      {:error, _} = error -> error
    end
  end

  defp load_subjects(refs) do
    person_ids = for {"person", id} <- refs, do: String.to_integer(id)
    requested_team_ids = for {"team", id} <- refs, do: String.to_integer(id)
    people = People.get_people_by_ids(person_ids)

    team_ids =
      Enum.uniq(requested_team_ids ++ Enum.flat_map(people, fn {_id, p} -> p.team_ids end))

    teams = Map.new(Repo.all(from t in Team, where: t.id in ^team_ids), &{&1.id, &1})

    if map_size(people) == length(person_ids) and
         Enum.all?(requested_team_ids, &Map.has_key?(teams, &1)) do
      {:ok, people, teams}
    else
      {:error, :not_found}
    end
  end

  defp load_policies(people, teams) do
    person_ids = people |> Map.values() |> Enum.map(&to_string(&1.id)) |> Enum.uniq()
    team_ids = Enum.map(teams, fn {id, _team} -> to_string(id) end)

    Repo.all(
      from p in ResourcePolicy,
        where:
          (p.resource_type == "person" and p.resource_id in ^person_ids) or
            (p.resource_type == "team" and p.resource_id in ^team_ids)
    )
    |> Map.new(&{{&1.resource_type, &1.resource_id}, &1})
  end

  defp contributors({"person", id}, people, teams) do
    person = Map.fetch!(people, String.to_integer(id))
    canonical = {"person", to_string(person.id)}

    team_refs =
      person.team_ids
      |> Enum.filter(&Map.has_key?(teams, &1))
      |> Enum.map(&{"team", to_string(&1)})

    {canonical, Enum.uniq([canonical | team_refs])}
  end

  defp contributors({"team", _id} = ref, _people, _teams), do: {ref, [ref]}

  defp effective_levels(resource, contributors, policies, defaults) do
    {classification, classification_sources} =
      maximum(contributors, :classification_level, policies, defaults)

    {clearance, clearance_sources} = maximum(contributors, :clearance_level, policies, defaults)

    %{
      resource: resource,
      classification_level: classification,
      clearance_level: clearance,
      sources: %{classification_level: classification_sources, clearance_level: clearance_sources}
    }
  end

  defp maximum(contributors, field, policies, defaults) do
    values =
      Enum.map(contributors, fn ref ->
        override = Map.get(policies, ref)
        value = if override, do: Map.fetch!(override, field)
        {ref, if(is_nil(value), do: Map.fetch!(defaults, field), else: value)}
      end)

    maximum = values |> Enum.map(&elem(&1, 1)) |> Enum.max()
    sources = for {ref, ^maximum} <- values, do: ref
    {maximum, Enum.sort(sources)}
  end
end
