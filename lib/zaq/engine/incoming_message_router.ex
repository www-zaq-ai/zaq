defmodule Zaq.Engine.IncomingMessageRouter do
  @moduledoc """
  Applies incoming-message routing policy to an Engine-routed `%Zaq.Event{}`.

  Channels dispatch unresolved incoming messages to Engine. For non-web channels,
  a valid prefilled Person in the event is not authority: connector-scoped author
  resolution supplies the Person. BO web chat may carry its internally trusted
  session-derived Person. This boundary trusts internal callers, not arbitrary
  external Event envelopes. Routing then produces executable fields for `NodeRouter`.
  """

  alias Zaq.Channels.EventNames
  alias Zaq.Engine.{Conversations, HistoryIngress, IncomingMessageRouting}
  alias Zaq.Engine.History.CommunicationPolicy
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Event
  alias Zaq.EventHop
  alias Zaq.Identity.ActorNormalizer
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter
  alias Zaq.People.IdentityResolver

  require Logger

  @doc "Routes an incoming-message event to its resolved destination."
  @spec route(Event.t()) :: Event.t()
  def route(%Event{request: %Incoming{} = incoming} = event) do
    incoming = Incoming.normalize_content(incoming)

    if Incoming.valid_content?(incoming) do
      route_valid_input(event, incoming)
    else
      %{event | response: {:error, :invalid_input}, next_hop: nil}
    end
  end

  def route(%Event{} = event),
    do: %{event | response: {:error, {:invalid_request, event.request}}}

  defp route_valid_input(event, incoming) do
    actor = preserve_invalid_person(event.actor, incoming.person)
    {incoming, actor} = discard_channel_person(incoming, actor)
    {incoming, person_resolved?} = resolve_person(incoming, event.opts)

    event =
      event
      |> Map.put(:request, incoming)
      |> Map.put(:actor, execution_actor(actor, incoming))

    case maybe_capture_history(event, person_resolved?) do
      :ok -> resolve_and_apply(event, person_resolved?)
      {:error, reason} -> %{event | response: {:error, reason}, next_hop: nil}
    end
  end

  defp resolve_and_apply(event, person_resolved?) do
    resolution =
      IncomingMessageRouting.resolve(
        event.request,
        Keyword.put(event.opts, :routing_actor, event.actor)
      )

    case resolution do
      {:error, reason} -> %{event | response: {:error, reason}, next_hop: nil}
      decision -> apply_resolution(event, decision, person_resolved?)
    end
  end

  defp maybe_capture_history(
         %Event{opts: opts, request: %Incoming{} = incoming, actor: actor},
         resolved?
       ) do
    kind = CommunicationPolicy.kind(incoming)

    cond do
      not match?({:ok, _}, kind) ->
        :ok

      not resolved? ->
        {:error, :unresolved_history_author}

      true ->
        {:ok, kind} = kind

        with {:ok, _} <- ExecutionActor.validate(actor),
             {:ok, _} <-
               HistoryIngress.capture_resolved(
                 incoming,
                 Incoming.person_id(incoming),
                 kind,
                 Keyword.get(opts, :identity_resolver, IdentityResolver)
               ) do
          :ok
        end
    end
  end

  defp preserve_invalid_person(actor, nil), do: actor

  defp preserve_invalid_person(actor, person) do
    case ExecutionActor.validate(%{person: person}) do
      {:ok, _} -> actor
      {:error, _} -> %{person: nil}
    end
  end

  defp discard_channel_person(%Incoming{provider: provider} = incoming, actor)
       when provider in [:web, "web"],
       do: {incoming, actor}

  defp discard_channel_person(%Incoming{} = incoming, actor) do
    incoming =
      case ExecutionActor.validate(%{person: incoming.person}) do
        {:ok, _} -> %{incoming | person: nil}
        {:error, _} -> incoming
      end

    actor =
      case ExecutionActor.validate(actor) do
        {:ok, %{person: _}} -> Map.drop(actor, [:person, "person", :person_id, "person_id"])
        _ -> actor
      end

    {incoming, actor}
  end

  # Internal callers stamp transport fields before Engine routing. Shape validation
  # does not attest the caller or connector; never derive an anonymous or system
  # identity from absent transport identity.
  defp execution_actor(actor, _incoming) when not is_map(actor) and not is_nil(actor), do: actor

  defp execution_actor(actor, incoming) do
    if explicit_identity?(actor) and
         match?({:error, _}, ExecutionActor.validate(actor)) do
      actor
    else
      finalize_execution_actor(actor, incoming)
    end
  end

  defp finalize_execution_actor(actor, incoming) do
    normalized = ActorNormalizer.from_incoming(actor, incoming)

    cond do
      not is_nil(ActorNormalizer.person(normalized)) ->
        promote_origin_actor(normalized, actor)

      explicit_identity?(actor) ->
        actor

      is_binary(incoming.author_id) ->
        channel_actor(normalized, incoming)

      true ->
        normalized
    end
  end

  defp channel_actor(actor, incoming) do
    if String.trim(incoming.author_id) == "" do
      actor
    else
      Map.merge(actor || %{}, %{
        kind: :channel_subject,
        subject:
          Jason.encode!([
            to_string(incoming.provider),
            incoming.routing_context.channel_config_id,
            incoming.author_id
          ])
      })
    end
  end

  # A BO origin may acquire a Person here. Do not erase a conflicting declaration
  # already supplied alongside a Person; strict execution validation must see it.
  defp promote_origin_actor(normalized, actor) do
    if is_map(actor) and not Map.has_key?(actor, :person) and not Map.has_key?(actor, "person") and
         (Map.get(actor, :kind) || Map.get(actor, "kind")) in [
           :bo_user,
           "bo_user",
           :channel_subject,
           "channel_subject"
         ] do
      Map.drop(normalized, [:kind, "kind", :subject, "subject"])
    else
      normalized
    end
  end

  defp explicit_identity?(actor) when is_map(actor) do
    Enum.any?(
      [:person, "person", :person_id, "person_id", :kind, "kind", :subject, "subject"],
      &Map.has_key?(actor, &1)
    )
  end

  defp explicit_identity?(_), do: false

  defp resolve_person(%Incoming{} = incoming, opts) do
    resolver = Keyword.get(opts, :identity_resolver, IdentityResolver)
    resolver_opts = Keyword.get(opts, :identity_opts, [])

    case resolver.resolve(incoming, resolver_opts) do
      {:ok, person} ->
        {%{incoming | person: resolver.person_payload(person)}, true}

      {:error, reason} ->
        if match?({:ok, _}, CommunicationPolicy.kind(incoming)) do
          Logger.warning(
            "[IncomingMessageRouter] History author resolution failed " <>
              "provider=#{incoming.provider} connector=#{incoming.routing_context.channel_config_id} " <>
              "reason=#{inspect(identity_error_category(reason))}"
          )
        end

        {incoming, false}
    end
  end

  # Changeset data and arbitrary resolver errors can contain profile/transport secrets.
  defp identity_error_category(%Ecto.Changeset{errors: errors}) do
    {:validation,
     Enum.map(errors, fn {field, {_message, opts}} ->
       {field, opts[:constraint] || opts[:validation] || :invalid}
     end)}
  end

  defp identity_error_category(reason) when is_atom(reason), do: reason
  defp identity_error_category(_reason), do: :identity_resolution_failed

  defp apply_resolution(%Event{} = event, %{mode: :agent} = resolution, person_resolved?) do
    configured_agent_id = resolution.configured_agent_id
    agent_hop_type = Keyword.get(event.opts, :agent_hop_type, :async)

    with {:ok, _actor} <- ExecutionActor.validate(event.actor),
         {:ok, binding} <- admit_incoming(event) do
      if binding.admitted? do
        event
        |> Map.put(:next_hop, EventHop.new(:agent, agent_hop_type, DateTime.utc_now()))
        |> Map.put(:name, EventNames.message_received(event.request, :agent_requested))
        |> Map.put(:opts,
          action: :run_pipeline,
          pipeline_opts: Keyword.get(event.opts, :pipeline_opts, [])
        )
        |> put_routing_assign(resolution, person_resolved?)
        |> put_conversation_binding(binding)
        |> maybe_put_agent_selection(configured_agent_id, resolution.source)
      else
        event
        |> Map.put(:response, {:ok, :duplicate_incoming})
        |> Map.put(:next_hop, nil)
        |> put_routing_assign(resolution, person_resolved?)
      end
    else
      {:error, reason} -> %{event | response: {:error, reason}, next_hop: nil}
    end
  end

  defp apply_resolution(%Event{} = event, %{mode: :silent} = resolution, person_resolved?) do
    %{event | response: :ok, next_hop: nil}
    |> put_routing_assign(resolution, person_resolved?)
  end

  defp apply_resolution(%Event{} = event, %{mode: :none} = resolution, person_resolved?) do
    event
    |> Map.put(:next_hop, nil)
    |> Map.put(:name, EventNames.message_received(event.request, :workflow_only))
    |> put_routing_assign(resolution, person_resolved?)
    |> fire_terminal_event()
  end

  defp fire_terminal_event(%Event{} = event) do
    router = Keyword.get(event.opts, :node_router, NodeRouter)

    opts =
      if event.opts[:chat_eligibility] == true,
        do: Keyword.delete(event.opts, :confidential),
        else: event.opts

    router.fire(%{event | opts: opts})
  end

  defp put_routing_assign(%Event{} = event, resolution, person_resolved?) do
    context = event.request.routing_context
    rule = resolution.rule

    routing = %{
      "mode" => Atom.to_string(resolution.mode),
      "source" => Atom.to_string(resolution.source),
      "rule_id" => rule && rule.id,
      "configured_agent_id" => resolution.configured_agent_id,
      "person_resolved" => person_resolved?,
      "channel_config_id" => context.channel_config_id,
      "retrieval_channel_id" => context.retrieval_channel_id,
      "topic_id" => context.topic_id,
      "provider" => to_string(event.request.provider)
    }

    %{event | assigns: Map.put(event.assigns || %{}, "incoming_message_routing", routing)}
  end

  defp admit_incoming(%Event{} = event) do
    conversations_module = Keyword.get(event.opts, :conversations_module, Conversations)
    conversations_module.admit_incoming(event.request)
  end

  defp put_conversation_binding(%Event{} = event, binding) do
    normalized = %{
      "conversation_id" => binding.conversation_id,
      "user_message_id" => binding.user_message_id,
      "finalization_token" => binding.finalization_token,
      "execution_id" => binding[:execution_id]
    }

    %{event | assigns: Map.put(event.assigns || %{}, "conversation_binding", normalized)}
  end

  defp maybe_put_agent_selection(%Event{} = event, configured_agent_id, source) do
    selection = %{"agent_id" => configured_agent_id, "source" => Atom.to_string(source)}
    %{event | assigns: Map.put(event.assigns || %{}, "agent_selection", selection)}
  end
end
