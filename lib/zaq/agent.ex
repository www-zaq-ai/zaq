defmodule Zaq.Agent do
  @moduledoc "Context for BO-managed custom agents."

  use Boundary,
    top_level?: true,
    check: [aliases: true],
    deps:
      Zaq.role_deps() ++
        [
          Zaq.Accounts.People,
          Zaq.Accounts.Person,
          Zaq.ActionCatalog,
          Zaq.Channels.EventNames,
          Zaq.Channels.Events,
          Zaq.ConnectorConfig.LiveUpdates,
          Zaq.Engine.Connect.ResolvedCredential,
          Zaq.Engine.Events,
          Zaq.Engine.Messages,
          Zaq.Engine.Resources.Fields,
          Zaq.Engine.Workflows.Action,
          Zaq.Engine.Workflows.EdgeCondition,
          Zaq.Engine.Workflows.FactLookup,
          Zaq.Engine.Workflows.Node,
          Zaq.Engine.Workflows.Step.Node,
          Zaq.HttpRequest,
          Zaq.Ingestion.Events,
          Zaq.Materialization,
          Zaq.Materialization.Handle,
          {Zaq.Permissions.ResourcePermission, :compile},
          Zaq.Repo,
          Zaq.System,
          Zaq.System.Command,
          Zaq.Types.EncryptedString
        ]

  import Ecto.Query

  alias Ecto.Changeset

  alias Zaq.Agent.{
    ConfiguredAgent,
    MCP,
    ProviderModels,
    ProviderSpec,
    QueryFilters,
    ServerManager,
    Skills
  }

  alias Zaq.Agent.Tools.Registry
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.System
  alias Zaq.System.AIProviderCredential
  alias Zaq.Utils.ParseUtils

  @spec list_agents() :: [ConfiguredAgent.t()]
  def list_agents do
    ConfiguredAgent
    |> order_by([a], asc: a.name)
    |> preload(:credential)
    |> Repo.all()
  end

  @spec list_active_agents() :: [ConfiguredAgent.t()]
  def list_active_agents do
    ConfiguredAgent
    |> where([a], a.active == true)
    |> order_by([a], asc: a.name)
    |> preload(:credential)
    |> Repo.all()
  end

  @spec list_conversation_enabled_agents() :: [ConfiguredAgent.t()]
  def list_conversation_enabled_agents do
    ConfiguredAgent
    |> where([a], a.active == true and a.conversation_enabled == true)
    |> order_by([a], asc: a.name)
    |> preload(:credential)
    |> Repo.all()
  end

  @spec list_agents_with_mcp_endpoint(integer()) :: [ConfiguredAgent.t()]
  def list_agents_with_mcp_endpoint(endpoint_id) when is_integer(endpoint_id) do
    ConfiguredAgent
    |> where([a], fragment("? @> ARRAY[?]::bigint[]", a.enabled_mcp_endpoint_ids, ^endpoint_id))
    |> order_by([a], asc: a.name)
    |> preload(:credential)
    |> Repo.all()
  end

  @spec list_agents_with_skill(integer()) :: [ConfiguredAgent.t()]
  def list_agents_with_skill(skill_id) when is_integer(skill_id) do
    ConfiguredAgent
    |> where([a], fragment("? @> ARRAY[?]::integer[]", a.enabled_skill_ids, ^skill_id))
    |> order_by([a], asc: a.name)
    |> preload(:credential)
    |> Repo.all()
  end

  @spec filter_agents(map(), keyword()) :: {[ConfiguredAgent.t()], non_neg_integer()}
  def filter_agents(filters, opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)

    base = build_filter_query(filters)
    total = Repo.aggregate(base, :count)

    agents =
      base
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> preload(:credential)
      |> Repo.all()

    {agents, total}
  end

  @spec get_agent_by_name(String.t()) :: {:ok, ConfiguredAgent.t()} | {:error, :agent_not_found}
  def get_agent_by_name(name) when is_binary(name) do
    case Repo.get_by(ConfiguredAgent, name: name) do
      nil -> {:error, :agent_not_found}
      agent -> {:ok, agent}
    end
  end

  @spec get_agent!(integer() | String.t()) :: ConfiguredAgent.t()
  def get_agent!(id), do: id |> parse_id!() |> do_get_agent!()

  @spec get_agent(integer() | String.t()) :: ConfiguredAgent.t() | nil
  def get_agent(id) do
    with {:ok, int_id} <- ParseUtils.parse_int_strict(id) do
      ConfiguredAgent
      |> preload(:credential)
      |> Repo.get(int_id)
    end
  end

  @doc """
  Returns the agents in `ids` as a map keyed by id, for bulk display lookups
  (e.g. rendering an agent name/model next to each `run_agent` workflow node).
  Unknown ids are simply absent from the result.
  """
  @spec get_agents_by_ids([integer()]) :: %{integer() => ConfiguredAgent.t()}
  def get_agents_by_ids(ids) when is_list(ids) do
    ConfiguredAgent
    |> where([a], a.id in ^Enum.uniq(ids))
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  @spec get_active_agent(integer() | String.t()) :: {:ok, ConfiguredAgent.t()} | {:error, atom()}
  def get_active_agent(id) do
    case get_agent(id) do
      %ConfiguredAgent{active: true} = agent -> {:ok, agent}
      %ConfiguredAgent{} -> {:error, :inactive_agent}
      nil -> {:error, :agent_not_found}
      :error -> {:error, :agent_not_found}
    end
  end

  @doc "Checks a registered tool key against an active agent's current direct and skill grants."
  @spec authorize_registered_tool(term(), term()) :: :ok | {:error, :action_not_authorized}
  def authorize_registered_tool(agent_id, tool_key)
      when is_integer(agent_id) and agent_id in 1..9_223_372_036_854_775_807 do
    with true <- Registry.native_tool_key?(tool_key) or Zaq.ActionCatalog.reference?(tool_key),
         {:ok, agent} <- get_active_agent(agent_id),
         true <- tool_key in Skills.provisioned_tool_keys(agent, Skills.enabled_for_agent(agent)) do
      :ok
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  def authorize_registered_tool(_agent_id, _tool_key), do: {:error, :action_not_authorized}

  @doc """
  Returns an agent eligible for conversation-channel routing.

  Eligibility requires both `active == true` and `conversation_enabled == true`.
  """
  @spec get_conversation_enabled_agent(integer() | String.t()) ::
          {:ok, ConfiguredAgent.t()} | {:error, atom()}
  def get_conversation_enabled_agent(id) do
    case get_agent(id) do
      %ConfiguredAgent{active: true, conversation_enabled: true} = agent -> {:ok, agent}
      %ConfiguredAgent{active: false} -> {:error, :inactive_agent}
      %ConfiguredAgent{conversation_enabled: false} -> {:error, :conversation_disabled}
      nil -> {:error, :agent_not_found}
    end
  end

  @spec create_agent(map(), map() | nil) :: {:ok, ConfiguredAgent.t()} | {:error, Changeset.t()}
  def create_agent(attrs, actor \\ nil) do
    %ConfiguredAgent{}
    |> save_changeset(attrs, actor)
    |> Repo.insert()
    |> preload_credential()
  end

  @spec update_agent(ConfiguredAgent.t(), map(), map() | nil) ::
          {:ok, ConfiguredAgent.t()} | {:error, Changeset.t()}
  def update_agent(%ConfiguredAgent{id: id}, attrs, actor \\ nil) do
    Repo.transact(fn ->
      ConfiguredAgent
      |> lock("FOR UPDATE")
      |> Repo.get!(id)
      |> save_changeset(attrs, actor)
      |> Repo.update()
    end)
    |> preload_credential()
  end

  defp save_changeset(agent, attrs, actor) do
    agent
    |> ConfiguredAgent.changeset(attrs)
    |> authorize_tool_changes(actor)
    |> apply_runtime_validations()
  end

  defp authorize_tool_changes(%Changeset{valid?: false} = changeset, _actor), do: changeset

  defp authorize_tool_changes(%Changeset{data: previous} = changeset, actor) do
    updated = Changeset.apply_changes(changeset)
    reenabled? = not previous.active and updated.active
    saved = Enum.uniq(previous.enabled_tool_keys || [])
    selected = Enum.uniq(updated.enabled_tool_keys || [])
    added = if reenabled?, do: selected, else: selected -- saved

    changeset
    |> Registry.authorize_tool_grants(:enabled_tool_keys, actor, added, saved -- selected)
    |> authorize_skill_changes(actor, previous, updated, reenabled?)
  end

  defp authorize_skill_changes(%Changeset{valid?: false} = changeset, _, _, _, _), do: changeset

  defp authorize_skill_changes(changeset, actor, previous, updated, reenabled?) do
    saved = previous.enabled_skill_ids || []
    selected = updated.enabled_skill_ids || []
    added = if reenabled?, do: selected, else: selected -- saved

    Registry.authorize_tool_grants(
      changeset,
      :enabled_skill_ids,
      actor,
      skill_tools(added),
      skill_tools(saved -- selected)
    )
  end

  defp skill_tools(ids) do
    %ConfiguredAgent{enabled_skill_ids: ids}
    |> Skills.enabled_for_agent()
    |> Enum.flat_map(&(&1.provided_tool_keys || []))
  end

  @spec delete_agent(ConfiguredAgent.t()) :: {:ok, ConfiguredAgent.t()} | {:error, Changeset.t()}
  def delete_agent(%ConfiguredAgent{} = agent) do
    usage_locations = usage_locations_for_agent(agent.id)

    if usage_locations == {:ok, []} do
      # Stop runtime first so a successful row delete cannot leave an orphaned
      # long-lived agent server behind if the node crashes before cleanup.
      # A concurrent admin update can still reference the agent after this check;
      # in that case the BO delete can be retried safely.
      _ = ServerManager.stop_server(agent)

      case usage_locations_for_agent(agent.id) do
        {:ok, []} ->
          Repo.delete(agent)

        error_or_usage ->
          usage_error(agent, error_or_usage)
      end
    else
      usage_error(agent, usage_locations)
    end
  end

  @spec change_agent(ConfiguredAgent.t(), map()) :: Changeset.t()
  def change_agent(%ConfiguredAgent{} = agent, attrs \\ %{}) do
    agent
    |> ConfiguredAgent.changeset(attrs)
    |> apply_runtime_validations(&catalog_model/2)
  end

  @spec provider_for_agent(ConfiguredAgent.t()) :: String.t() | nil
  def provider_for_agent(%ConfiguredAgent{credential: %{provider: provider}})
      when is_binary(provider), do: provider

  def provider_for_agent(%ConfiguredAgent{credential_id: credential_id})
      when is_integer(credential_id) do
    case System.get_ai_provider_credential(credential_id) do
      %{provider: provider} when is_binary(provider) -> provider
      _ -> nil
    end
  end

  def provider_for_agent(_), do: nil

  @spec runtime_provider_for_agent(ConfiguredAgent.t()) :: {:ok, atom()} | {:error, atom()}
  def runtime_provider_for_agent(%ConfiguredAgent{} = configured_agent) do
    with {:ok, spec} <- ProviderSpec.build(configured_agent), do: {:ok, spec.provider}
  end

  @spec agent_server_id(integer() | String.t()) :: String.t()
  def agent_server_id(agent_id), do: "configured_agent_#{agent_id}"

  defp do_get_agent!(id) do
    ConfiguredAgent
    |> preload(:credential)
    |> Repo.get!(id)
  end

  defp preload_credential({:ok, %ConfiguredAgent{} = agent}),
    do: {:ok, Repo.preload(agent, :credential)}

  defp preload_credential(other), do: other

  defp apply_runtime_validations(
         changeset,
         resolve_model \\ &ProviderModels.model_for_credential/2
       )

  defp apply_runtime_validations(%Changeset{} = changeset, resolve_model) do
    credential = credential_from_changeset(changeset)
    provider = if credential, do: credential.provider

    changeset
    |> validate_runtime_provider(credential, resolve_model)
    |> validate_tool_capability(provider)
    |> validate_mcp_endpoint_assignments()
  end

  defp validate_mcp_endpoint_assignments(%Changeset{} = changeset) do
    ids = Changeset.get_field(changeset, :enabled_mcp_endpoint_ids) || []

    unknown_ids =
      ids
      |> Enum.uniq()
      |> Enum.reject(fn endpoint_id ->
        match?(%MCP.Endpoint{}, MCP.get_mcp_endpoint(endpoint_id))
      end)

    if unknown_ids == [] do
      changeset
    else
      Changeset.add_error(
        changeset,
        :enabled_mcp_endpoint_ids,
        "contains unknown MCP endpoint ids: #{Enum.join(unknown_ids, ", ")}"
      )
    end
  end

  defp validate_tool_capability(%Changeset{} = changeset, provider) do
    agent = Changeset.apply_changes(changeset)
    keys = Skills.provisioned_tool_keys(agent, Skills.enabled_for_agent(agent))

    if keys == [] do
      changeset
    else
      credential_id = Changeset.get_field(changeset, :credential_id)
      model = Changeset.get_field(changeset, :model)
      provider_id = provider || provider_from_credential_id(credential_id)

      case Registry.model_tool_capability(provider_id, model) do
        :unsupported ->
          Changeset.add_error(
            changeset,
            :enabled_tool_keys,
            "selected model does not support tool calling"
          )

        _ ->
          changeset
      end
    end
  end

  defp catalog_model(credential, model_id),
    do: ProviderModels.model(credential.provider, model_id)

  defp validate_runtime_provider(%Changeset{} = changeset, nil, _resolve_model), do: changeset

  defp validate_runtime_provider(
         %Changeset{} = changeset,
         %AIProviderCredential{} = credential,
         resolve_model
       ) do
    configured_agent =
      changeset
      |> Changeset.apply_changes()
      |> Map.put(:credential, credential)

    case ProviderSpec.build(configured_agent) do
      {:ok, _spec} ->
        model = resolve_model.(credential, configured_agent.model)

        ConfiguredAgent.validate_token_budget(changeset, model)

      {:error, reason} ->
        Changeset.add_error(
          changeset,
          :credential_id,
          "selected provider cannot be used at runtime (#{reason})"
        )
    end
  end

  defp credential_from_changeset(%Changeset{} = changeset) do
    credential_id = Changeset.get_field(changeset, :credential_id)

    case {credential_id, changeset.data} do
      {nil, _data} ->
        nil

      {^credential_id,
       %ConfiguredAgent{
         credential_id: ^credential_id,
         credential: %AIProviderCredential{} = credential
       }} ->
        credential

      _ ->
        System.get_ai_provider_credential(credential_id)
    end
  end

  defp provider_from_credential_id(nil), do: nil

  defp provider_from_credential_id(credential_id) do
    case System.get_ai_provider_credential(credential_id) do
      %{provider: provider} when is_binary(provider) -> provider
      _ -> nil
    end
  end

  defp usage_locations_for_agent(agent_id) do
    event = Event.new(%{agent_id: agent_id}, :engine, opts: [action: :agent_routing_usage])
    NodeRouter.dispatch(event).response
  end

  defp usage_error(agent, {:ok, locations}), do: {:error, in_use_changeset(agent, locations)}

  defp usage_error(agent, _error) do
    changeset =
      agent
      |> Changeset.change()
      |> Changeset.add_error(:base, "Could not check agent routing usage")

    {:error, changeset}
  end

  defp in_use_changeset(%ConfiguredAgent{} = agent, usage_locations) do
    message =
      usage_locations
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map_join("\n", &"- #{&1}")
      |> then(&"Agent is in use by:\n#{&1}")

    agent
    |> Changeset.change()
    |> Changeset.add_error(:base, message)
  end

  defp build_filter_query(filters) do
    name = Map.get(filters, "name", "")
    model = Map.get(filters, "model", "")
    conversation = Map.get(filters, "conversation_enabled", "all")
    active = Map.get(filters, "active", "all")
    sovereign = Map.get(filters, "sovereign", "all")

    ConfiguredAgent
    |> order_by([a], asc: a.name)
    |> QueryFilters.maybe_filter_ilike(name, :name)
    |> maybe_filter_model(model)
    |> maybe_filter_conversation(conversation)
    |> maybe_filter_active(active)
    |> maybe_filter_sovereign(sovereign)
  end

  defp maybe_filter_model(query, ""), do: query

  defp maybe_filter_model(query, model) do
    escaped = String.replace(model, "%", "\\%")
    from(a in query, where: ilike(a.model, ^"%#{escaped}%"))
  end

  defp maybe_filter_conversation(query, "enabled"),
    do: from(a in query, where: a.conversation_enabled == true)

  defp maybe_filter_conversation(query, "disabled"),
    do: from(a in query, where: a.conversation_enabled == false)

  defp maybe_filter_conversation(query, _), do: query

  defp maybe_filter_active(query, "active"), do: from(a in query, where: a.active == true)
  defp maybe_filter_active(query, "inactive"), do: from(a in query, where: a.active == false)
  defp maybe_filter_active(query, _), do: query

  defp maybe_filter_sovereign(query, "sovereign") do
    from(a in query,
      join: c in assoc(a, :credential),
      where: c.sovereign == true
    )
  end

  defp maybe_filter_sovereign(query, "non_sovereign") do
    from(a in query,
      join: c in assoc(a, :credential),
      where: c.sovereign == false
    )
  end

  defp maybe_filter_sovereign(query, _), do: query

  defp parse_id!(id) do
    case ParseUtils.parse_int_strict(id) do
      {:ok, int} -> int
      :error -> raise ArgumentError, "invalid id: #{inspect(id)}"
    end
  end
end
