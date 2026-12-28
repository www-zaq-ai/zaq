defmodule Zaq.Engine.Extension.ProviderActions do
  @moduledoc """
  Authorizes exact provider Action references and exposes granted local Jido
  entries. The peer never chooses the callback or the ZAQ execution principal.
  """

  alias Jido.Action.Catalog.Entry
  alias Zaq.Accounts.{BOActor, People}
  alias Zaq.Contracts.ExternalAction, as: Contract
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.{ExternalActionContext, ProviderCatalog, ProviderSchema}
  alias Zaq.Engine.Workflows.Actions.ExternalAction
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter

  @doc "Handles confidential Engine requests from the supported host entry points."
  def handle_event(%Event{} = event) do
    response =
      if event.opts[:confidential] == true do
        request(event.request, event.actor)
      else
        {:error, :action_not_authorized}
      end

    %{event | request: nil, response: response}
  end

  @doc "Pins a scheduled target to the catalog of the authenticated calling stream."
  def schedule_target({runtime, generation}, key, params) do
    with {:ok, owner, entries} <- Extension.provider_origin(runtime, generation),
         {:ok, entry} <- Map.fetch(entries, key),
         true <- ProviderSchema.valid?(entry.input_schema, params) do
      {:ok, owner, reference(owner, key, entry)}
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  def schedule_target(_, _key, _params), do: {:error, :action_not_authorized}

  defp request(%{operation: :entries, keys: keys}, _actor) when is_list(keys) do
    with {:ok, owner, entries} <- Extension.provider_catalog() do
      requested = MapSet.new(keys)

      tools =
        for {key, entry} <- entries,
            reference = reference(owner, key, entry),
            Enum.any?([reference, key, tool_name(key)], &MapSet.member?(requested, &1)),
            do: tool(reference, entry, owner)

      {:ok, tools}
    end
  end

  defp request(%{operation: :browse}, actor) do
    with {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(actor),
         {:ok, owner, entries} <- Extension.provider_catalog() do
      {:ok,
       Enum.map(entries, fn {key, entry} ->
         entry
         |> Map.drop([:output_schema, :input_schema])
         |> Map.put(:reference, reference(owner, key, entry))
       end)}
    else
      _ -> {:error, :unavailable}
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
         actor
       )
       when is_map(params) and is_map(lineage) and is_map(provenance) do
    with {:ok, actor} <- ExecutionActor.validate(actor),
         :ok <- authorize(source, reference, actor),
         {:ok, owner, entry} <- lookup(reference),
         {:ok, context} <- ExternalActionContext.project(actor, source, lineage, provenance) do
      target = %{
        owner: owner,
        key: entry.key,
        version: entry.version,
        contract: ProviderCatalog.contract(entry)
      }

      Extension.provider_execute(target, params, context)
    end
  end

  defp request(_, _actor), do: {:error, :invalid_argument}

  defp authorize(:agent, reference, actor) do
    with true <- Contract.reference?(reference),
         true <- current_actor?(actor) do
      %{response: response} =
        Event.new(%{action_key: reference}, :agent,
          actor: actor,
          opts: [action: :authorize_registered_action, confidential: true, rpc_timeout_ms: 3_000]
        )
        |> NodeRouter.dispatch()

      response
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  defp authorize(:workflow, reference, actor) do
    with true <- Contract.reference?(reference),
         {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(actor) do
      :ok
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  defp authorize(:schedule, reference, %{kind: :system, subject: owner}) do
    case Extension.provider_catalog() do
      {:ok, ^owner, entries} ->
        authorize_provider_reference(owner, reference, entries)

      _ ->
        {:error, :unavailable}
    end
  end

  defp authorize(:schedule, reference, actor), do: authorize(:agent, reference, actor)

  defp authorize(_source, _reference, _actor), do: {:error, :action_not_authorized}

  defp authorize_provider_reference(owner, id, entries) do
    if Enum.any?(entries, fn {key, entry} -> reference(owner, key, entry) == id end),
      do: :ok,
      else: {:error, :action_not_authorized}
  end

  defp current_actor?(%{person: %{id: id}}),
    do: not is_nil(People.get_active_literal_person(id))

  defp current_actor?(%{kind: :bo_user} = actor),
    do: match?({:ok, _}, BOActor.current_user(actor))

  defp current_actor?(%{kind: :channel_subject}), do: true
  defp current_actor?(_actor), do: false

  defp lookup(reference) do
    with true <- Contract.reference?(reference),
         {:ok, owner, entries} <- Extension.provider_catalog(),
         {_key, entry} <-
           Enum.find(entries, fn {key, entry} -> reference(owner, key, entry) == reference end) do
      {:ok, owner, entry}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp reference(owner, key, entry),
    do: Contract.reference(owner, key, entry.version, ProviderCatalog.contract(entry))

  defp tool(reference, entry, owner) do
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
        schedule_owner: owner,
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
