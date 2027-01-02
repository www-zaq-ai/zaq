defmodule Zaq.Engine.Extension.ProviderActions do
  @moduledoc """
  Authorizes catalog discovery and exact provider Action references. The peer
  never chooses the local Jido callback or the ZAQ execution principal.
  """

  alias Jido.Action.Catalog.Entry
  alias Zaq.Accounts.{BOActor, People}
  alias Zaq.Agent.Events, as: AgentEvents
  alias Zaq.Contracts.ExternalAction, as: Contract
  alias Zaq.Engine.Extension

  alias Zaq.Engine.Extension.{
    ExternalAction,
    ExternalActionContext,
    ProviderAccessFailure,
    ProviderCatalog,
    ProviderPermissions,
    ProviderSchema
  }

  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter

  @schedule_subject "gateway"

  @doc "Handles confidential Engine requests from the supported host entry points."
  def handle_event(%Event{} = event) do
    response =
      if event.opts[:confidential] == true do
        request(event.request, event.actor, event.opts[:skip_permissions] == true)
      else
        {:error, :action_not_authorized}
      end

    %{event | request: nil, response: response}
  end

  @doc "Pins a scheduled target to the catalog of the authenticated calling stream."
  def schedule_target({runtime, generation}, key, params) do
    with {:ok, entries} <- Extension.provider_origin(runtime, generation),
         {:ok, entry} <- Map.fetch(entries, key),
         true <- ProviderSchema.valid?(entry.input_schema, params) do
      {:ok, @schedule_subject, reference(key, entry)}
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  def schedule_target(_, _key, _params), do: {:error, :action_not_authorized}

  @doc "Checks current People requirements after the scheduler authorizes its target and actor."
  def schedule_access(reference, actor) do
    if Contract.reference?(reference) do
      with {:ok, snapshot} <- Extension.provider_permission_snapshot(),
           {:ok, entry} <- lookup(reference, snapshot.entries) do
        access = %{permission_actor: {actor, scheduled_bypass?(actor)}}

        ProviderPermissions.check_grants(
          access,
          entry.required_permissions,
          snapshot.permissions,
          snapshot.publication
        )
      else
        {:error, :unavailable} -> ProviderAccessFailure.failure(:authorization_unavailable)
      end
      |> schedule_failure()
    else
      :ok
    end
  end

  defp schedule_failure({:error, {:provider_access, _, _} = reason}),
    do: {:error, ProviderAccessFailure.to_action_error(reason)}

  defp schedule_failure(result), do: result

  @doc "Restores the resource bypass for an authorized Gateway service job or current super admin."
  def scheduled_bypass?(%{kind: :system, subject: @schedule_subject}), do: true

  def scheduled_bypass?(actor),
    do: match?({:ok, %{role: %{name: "super_admin"}}}, BOActor.current_user(actor))

  defp request(%{operation: :entries, keys: keys}, _actor, _skip?) when is_list(keys) do
    with {:ok, entries} <- Extension.provider_catalog() do
      requested = MapSet.new(keys)

      tools =
        for {key, entry} <- entries,
            reference = reference(key, entry),
            Enum.any?([reference, key, tool_name(key)], &MapSet.member?(requested, &1)),
            do: tool(reference, entry)

      {:ok, tools}
    end
  end

  defp request(%{operation: :browse}, actor, _skip?) do
    with :ok <- BOActor.authorize_super_admin(actor),
         {:ok, entries} <- Extension.provider_catalog() do
      {:ok,
       Enum.map(entries, fn {key, entry} ->
         entry
         |> Map.take([:key, :name, :description, :version])
         |> Map.put(:reference, reference(key, entry))
       end)}
    end
  end

  defp request(
         %{
           operation: :execute,
           reference: reference,
           params: params,
           source: source,
           lineage: lineage,
           provenance: provenance
         },
         actor,
         skip?
       )
       when is_map(params) and is_map(lineage) and is_map(provenance) do
    with {:ok, actor} <- ExecutionActor.validate(actor),
         {:ok, entry} <- lookup(reference),
         :ok <- verify_source(source, reference, actor, skip?),
         {:ok, context} <- ExternalActionContext.project(actor, source, lineage, provenance) do
      target =
        entry.key
        |> ProviderCatalog.target(entry)
        |> Map.put(:authorize, fn -> verify_source(source, reference, actor, skip?) end)
        |> Map.put(:permission_actor, {actor, skip?})

      target
      |> Extension.provider_execute(params, context)
      |> disclose_result(target.authorize)
    end
  end

  defp request(_, _actor, _skip?), do: {:error, :invalid_argument}

  defp disclose_result({:ok, _} = result, authorize) do
    case authorize.() do
      :ok -> result
      {:error, _} -> {:error, :outcome_unknown}
    end
  end

  defp disclose_result(result, _authorize), do: result

  defp verify_source(source, reference, actor, skip?) do
    case authorize(source, reference, actor, skip?) do
      {:error, {failure, _}} when failure in [:service_unavailable, :invalid_event] ->
        ProviderAccessFailure.failure(:authorization_unavailable)

      {:error, {:rpc_failed, _, _}} ->
        ProviderAccessFailure.failure(:authorization_unavailable)

      {:error, :dispatch_unavailable} ->
        ProviderAccessFailure.failure(:authorization_unavailable)

      result ->
        result
    end
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      ProviderAccessFailure.failure(:authorization_unavailable)
  end

  defp authorize(:schedule, _reference, %{kind: :system, subject: @schedule_subject}, _skip?),
    do: :ok

  defp authorize(source, reference, actor, _skip?) when source in [:agent, :schedule] do
    if current_actor?(actor) do
      reference
      |> AgentEvents.registered_action_grant(actor, rpc_timeout_ms: 3_000)
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)
    else
      {:error, :action_not_authorized}
    end
  end

  defp authorize(:workflow, _reference, %{kind: :system}, true), do: :ok

  defp authorize(:workflow, _reference, actor, _skip?) do
    case BOActor.current_user(actor) do
      {:ok, %{role: %{name: "super_admin"}}} -> :ok
      _ -> {:error, :action_not_authorized}
    end
  end

  defp authorize(_source, _reference, _actor, _skip?), do: {:error, :action_not_authorized}

  defp current_actor?(%{person: %{id: id}}),
    do: not is_nil(People.get_active_literal_person(id))

  defp current_actor?(%{kind: :bo_user} = actor),
    do: match?({:ok, _}, BOActor.current_user(actor))

  defp current_actor?(%{kind: :channel_subject}), do: true
  defp current_actor?(_actor), do: false

  defp lookup(reference) do
    with true <- Contract.reference?(reference),
         {:ok, entries} <- Extension.provider_catalog() do
      lookup(reference, entries)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp lookup(reference, entries) do
    case Enum.find(entries, fn {key, entry} -> reference(key, entry) == reference end) do
      {_key, entry} -> {:ok, entry}
      nil -> {:error, :unavailable}
    end
  end

  defp reference(key, entry),
    do: ProviderCatalog.reference(key, entry.version, ProviderCatalog.contract(entry))

  defp tool(reference, entry) do
    Entry.from_module!(ExternalAction,
      id: reference,
      name: tool_name(entry.key),
      title: entry.name,
      description: entry.description,
      version: entry.version,
      source: :runtime,
      timeout: 65_000,
      metadata: %{
        single_attempt: true,
        confidential: true,
        schedule_owner: @schedule_subject,
        prepare_params: &ProviderSchema.prepare_params/2
      },
      input_schema: entry.input_schema,
      output_schema: entry.output_schema
    )
  end

  defp tool_name(key) do
    readable = key |> String.replace(".", "_") |> String.slice(0, 46)
    suffix = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    readable <> "_" <> suffix
  end
end
