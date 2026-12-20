defmodule Zaq.ResourcePolicies do
  @moduledoc """
  Resource-policy persistence and Back Office administration.

  The Engine route gates administration on deployment readiness. Internal
  resolution does not grant policy visibility or mutation rights.

  Administration requires the current BO User's role capabilities. People and
  Teams are policy subjects, never administrators; their portal/content grants
  and clearance levels cannot authorize policy reads or mutations. No policy
  operation creates administrative ResourcePermission grants or creation scopes.

  Data-source documents/folders own policy through their existing source-permission
  identities. An indexed document can locate its verified source; it cannot own
  an override.
  """

  import Ecto.Query

  alias Zaq.Accounts.BOAuthorization
  alias Zaq.Engine.DataSources.ResourceCatalog
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.Repo
  alias Zaq.ResourcePolicies.{ResourceRef, SourceResolver}
  alias Zaq.Storage.EntryCatalog

  @lookup_batch_size 1000
  @admin_batch_size 50

  @doc "False until the full enforcement deployment contract has been implemented."
  @spec ready?() :: boolean()
  def ready?, do: false

  @doc """
  Looks up a registered target for internal security resolution, without exposing it.

  A valid target without a row returns `{:ok, nil}`. Invalid coordinates are errors.
  Repository failures propagate; they must never be mistaken for default policy.
  This lookup does not assert that the target still exists in its owning domain.
  It is not a hierarchy resolver: callers must establish verified source identity
  before lookup. An ingestion-document reference returns `:unresolved_source`,
  not an absent row/default policy.
  """
  @spec fetch(term()) ::
          {:ok, ResourcePolicy.t() | nil} | {:error, :invalid_resource | :unresolved_source}
  def fetch(resource) do
    with {:ok, {type, id}} <- ResourceRef.new(resource) do
      {:ok, Repo.get_by(ResourcePolicy, resource_type: type, resource_id: id)}
    end
  end

  @doc "Loads policy rows for canonical targets in bounded batches for internal resolution."
  @spec fetch_many([ResourceRef.t()]) ::
          {:ok, %{ResourceRef.t() => ResourcePolicy.t()}} | {:error, term()}
  def fetch_many(resources) do
    resources
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {type, ids} ->
      ids
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(@lookup_batch_size)
      |> Enum.map(&{type, &1})
    end)
    |> Enum.reduce(%{}, fn {type, ids}, acc ->
      rows =
        Repo.all(
          from p in ResourcePolicy, where: p.resource_type == ^type and p.resource_id in ^ids
        )

      Enum.reduce(rows, acc, &Map.put(&2, {&1.resource_type, &1.resource_id}, &1))
    end)
    |> then(&{:ok, &1})
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error, {:policy_database_error, error}}
  end

  @doc "Reads a policy only after its independent policy-view authorization."
  @spec read(term(), term()) :: {:ok, ResourcePolicy.t()} | {:error, term()}
  def read(actor, policy_id) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :view_resource_policies),
         {:ok, policy} <- policy_by_id(policy_id),
         {:ok, _ref} <- ResourceRef.new({policy.resource_type, policy.resource_id}) do
      {:ok, policy}
    end
  end

  @doc "Reads explicit policy rows in target order after verifying every requested target."
  def read_targets(actor, targets)
      when is_list(targets) and length(targets) in 1..@admin_batch_size do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :view_resource_policies),
         {:ok, refs} <- verify_targets(targets),
         {:ok, rows} <- fetch_many(refs) do
      {:ok, Enum.map(refs, &{&1, Map.get(rows, &1)})}
    end
  end

  def read_targets(_, _), do: {:error, :invalid_request}

  @doc "Creates an explicit policy for a verified target without replacing an existing row."
  def create_for_target(actor, target, attrs) when is_map(attrs) and not is_struct(attrs) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :add_resource_policies),
         {:ok, ref} <- verify_target(target) do
      write_verified_target(ref, fn -> insert_policy(ref, attrs) end)
    end
  end

  def create_for_target(_, _, _), do: {:error, :invalid_request}

  @doc "Updates the verified target's existing override using its current policy version."
  def update_for_target(actor, target, expected_version, attrs)
      when is_integer(expected_version) and is_map(attrs) and not is_struct(attrs) and
             map_size(attrs) > 0 do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :edit_resource_policies),
         {:ok, ref} <- verify_target(target) do
      write_verified_target(ref, fn -> update_target_policy(ref, expected_version, attrs) end)
    end
  end

  def update_for_target(_, _, _, _), do: {:error, :invalid_request}

  @doc """
  Creates a policy under BO role authority, without creating ACL grants.

  Accepts native targets. Use `create_for_target/3` when a source requires
  owner verification.
  """
  @spec create(term(), term(), term()) :: {:ok, ResourcePolicy.t()} | {:error, term()}
  def create(actor, resource, attrs) when is_map(attrs) and not is_struct(attrs) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :add_resource_policies),
         {:ok, ref} <- ResourceRef.new(resource),
         :ok <- target_exists(ref) do
      insert_policy(ref, attrs)
    end
  end

  def create(_, _, _), do: {:error, :invalid_request}

  @doc "Edits independent overrides with policy-edit authority and a required version."
  @spec update(term(), term(), term(), term()) :: {:ok, ResourcePolicy.t()} | {:error, term()}
  def update(actor, policy_id, expected_version, attrs)
      when is_map(attrs) and not is_struct(attrs) and is_integer(expected_version) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :edit_resource_policies),
         {:ok, policy} <- policy_by_id(policy_id),
         {:ok, ref} <- ResourceRef.new({policy.resource_type, policy.resource_id}),
         :ok <- target_exists(ref) do
      update_policy(policy, expected_version, attrs)
    end
  end

  def update(_, _, _, _), do: {:error, :invalid_request}

  defp write_verified_target(ref, write) do
    Repo.transact(fn ->
      with :ok <- lock_current_target(ref), do: write.()
    end)
  end

  defp update_target_policy({type, id}, expected_version, attrs) do
    case Repo.get_by(ResourcePolicy, resource_type: type, resource_id: id) do
      %ResourcePolicy{} = policy -> update_policy(policy, expected_version, attrs)
      nil -> {:error, :not_found}
    end
  end

  defp verify_targets(targets) do
    targets
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn target, {:ok, refs} ->
      case verify_target(target) do
        {:ok, ref} -> {:cont, {:ok, Map.put(refs, target, ref)}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, refs} -> {:ok, Enum.map(targets, &Map.fetch!(refs, &1))}
      error -> error
    end
  end

  defp verify_target(target) do
    with {:ok, {ref, _type}} <- verify_visibility_target(target), do: {:ok, ref}
  end

  @doc "Resolves canonical coordinates and governed type without authorizing policy access."
  def verify_visibility_target(%{resource_type: "storage_entry", resource_id: id} = target) do
    case Map.fetch(target, :disk_config_id) do
      {:ok, config_id} -> verify_source({:disk_source, id, config_id})
      :error -> {:error, :source_route_required}
    end
  end

  def verify_visibility_target(%{disk_config_id: _}), do: {:error, :invalid_resource}

  def verify_visibility_target(%{resource_type: type, resource_id: id})
      when type in ["data_source", "document"],
      do: verify_source({type, id})

  def verify_visibility_target(%{resource_type: type, resource_id: id}) do
    with {:ok, ref} <- ResourceRef.new({type, id}),
         :ok <- target_exists(ref) do
      {:ok, {ref, type}}
    end
  end

  def verify_visibility_target(_), do: {:error, :invalid_resource}

  # Ownership is checked independently of access to the underlying content.
  defp verify_source(input) do
    with {:ok, {ref, kind}} <- SourceResolver.verify_target_kind(input, %{skip_permissions: true}) do
      {:ok, {ref, visibility_source_type(kind)}}
    end
  end

  defp visibility_source_type(:file), do: "source_file"
  defp visibility_source_type(:folder), do: "source_folder"

  defp lock_current_target({"storage_entry", id}) do
    from(e in EntryCatalog,
      where: e.id == ^id and is_nil(e.deleted_at) and not is_nil(e.mount_id)
    )
    |> lock_target()
  end

  defp lock_current_target({"data_source", _id} = ref) do
    with {:ok, route} <- ResourceRef.decode_data_source(ref) do
      from(r in ResourceCatalog,
        where:
          r.provider == ^route.provider and r.config_id == ^route.config_id and
            r.native_id == ^route.provider_record_id and r.complete and is_nil(r.deleted_at)
      )
      |> lock_target()
    end
  end

  defp lock_current_target({type, "default"})
       when type in ["configured_agent", "ai_provider_credential"],
       do: :ok

  # Registration is code-defined; there is no mutable target row to lock.
  defp lock_current_target({"agent_tool", _key}), do: :ok

  defp lock_current_target({_type, id} = ref) do
    with {:ok, schema} <- ResourceRef.target_schema(ref) do
      from(r in schema, where: r.id == ^id) |> lock_target()
    end
  end

  defp lock_target(query) do
    if Repo.one(from r in query, select: true, lock: "FOR SHARE"),
      do: :ok,
      else: {:error, :not_found}
  end

  defp insert_policy(ref, attrs) do
    with :ok <- validate_clearance_override(ref, attrs) do
      %ResourcePolicy{}
      |> ResourcePolicy.changeset(policy_params(ref, attrs))
      |> Repo.insert()
      |> creation_result()
    end
  end

  defp update_policy(%{lock_version: version} = policy, version, attrs) do
    ref = {policy.resource_type, policy.resource_id}

    with :ok <- validate_clearance_override(ref, attrs) do
      policy
      |> ResourcePolicy.changeset(attrs)
      |> Repo.update(stale_error_field: :lock_version)
      |> edit_result()
    end
  end

  defp update_policy(_policy, _version, _attrs), do: {:error, :conflict}

  defp validate_clearance_override(ref, attrs) do
    clearance_supplied? =
      Map.has_key?(attrs, :clearance_level) or Map.has_key?(attrs, "clearance_level")

    if clearance_supplied? and not ResourceRef.clearance_eligible?(ref),
      do: {:error, :unsupported_clearance},
      else: :ok
  end

  defp policy_params({type, id}, attrs) do
    attrs
    |> Map.drop([:resource_type, :resource_id, "resource_type", "resource_id"])
    |> Map.merge(%{resource_type: type, resource_id: id})
  end

  defp creation_result({:error, %Ecto.Changeset{} = changeset} = error) do
    if unique_target_error?(changeset), do: {:error, :already_exists}, else: error
  end

  defp creation_result(result), do: result

  defp unique_target_error?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_message, metadata}} ->
      metadata[:constraint] == :unique and
        metadata[:constraint_name] == "resource_policies_target_index"
    end)
  end

  defp edit_result({:error, %Ecto.Changeset{} = changeset} = error) do
    if Keyword.has_key?(changeset.errors, :lock_version), do: {:error, :conflict}, else: error
  end

  defp edit_result(result), do: result

  defp policy_by_id(id) do
    with {:ok, {"resource_policy", normalized}} <- ResourceRef.new({"resource_policy", id}),
         %ResourcePolicy{} = policy <- Repo.get(ResourcePolicy, normalized) do
      {:ok, policy}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp target_exists({type, "default"})
       when type in ["configured_agent", "ai_provider_credential"],
       do: :ok

  defp target_exists({"agent_tool", key}) do
    event =
      Event.new(%{key: key}, :agent,
        opts: [action: :verify_registered_policy_tool, confidential: true]
      )

    case NodeRouter.dispatch(event) do
      %Event{response: :ok} -> :ok
      %Event{response: {:error, :not_found}} -> {:error, :not_found}
      _ -> {:error, :unresolved_source}
    end
  end

  defp target_exists({_type, id} = ref) do
    with {:ok, schema} <- ResourceRef.target_schema(ref) do
      if Repo.get(schema, id), do: :ok, else: {:error, :not_found}
    end
  end
end
