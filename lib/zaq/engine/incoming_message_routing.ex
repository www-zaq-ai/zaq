defmodule Zaq.Engine.IncomingMessageRouting do
  @moduledoc """
  Context for incoming-message routing rules and resolution.

  This module is the single source of truth for incoming-message routing policy.
  Channel bridges may provide routing facts, but they must not resolve the final
  destination outside this context.

  Clearing a scoped rule preserves inheritance. If no eligible configured agent
  or explicit rule matches, routing resolves to `:none` (workflow-only).
  """

  import Ecto.Query

  alias Ecto.Changeset
  alias Zaq.Agent
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.IncomingMessageRoutingRule
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.RoutingConditionWorkflow
  alias Zaq.Engine.RoutingWorkflowReferences
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.MapUtils
  alias Zaq.Repo
  alias Zaq.Utils.ParseUtils

  @type source ::
          :incoming
          | :topic
          | :channel
          | :provider
          | :global
          | :person_topic
          | :person_channel
          | :person_provider
          | :person_global
          | :no_matching_rule
  @scope_keys [:person_id, :channel_config_id, :retrieval_channel_id, :topic_id]

  @doc "Lists routing rules that prevent deleting a configured agent."
  def agent_usage(agent_id) do
    IncomingMessageRoutingRule
    |> where([rule], rule.configured_agent_id == ^agent_id)
    |> join(:left, [rule], config in ChannelConfig, on: config.id == rule.channel_config_id)
    |> preload([rule, config], channel_config: config)
    |> Repo.all()
    |> Enum.map(&usage_label/1)
  end

  defp usage_label(%{retrieval_channel_id: id}) when not is_nil(id),
    do: "incoming routing channel rule #{id}"

  defp usage_label(%{topic_id: topic_id, channel_config: config}) when not is_nil(topic_id),
    do: "incoming routing topic #{provider_label(config)}:#{topic_id}"

  defp usage_label(%{channel_config_id: id, channel_config: config}) when not is_nil(id),
    do: "incoming routing provider #{provider_label(config)}"

  defp usage_label(_rule), do: "incoming routing global default"

  defp provider_label(%ChannelConfig{provider: provider}), do: provider
  defp provider_label(_config), do: "unknown"

  @doc """
  Returns a read-only changeset including current database-backed agent eligibility
  and channel ownership validation. Persistence rechecks these policies inside its
  transaction; database constraints remain authoritative for uniqueness.
  """
  def change_rule(%IncomingMessageRoutingRule{} = rule, attrs \\ %{}) do
    rule
    |> IncomingMessageRoutingRule.changeset(attrs)
    |> IncomingMessageRoutingRule.validate_policy(Repo)
  end

  @doc """
  Creates or updates a rule struct, preserving loaded identity, or the rule at a scope.
  `on_conflict: :nothing` attempts a fresh insert without reading or updating an
  existing rule. A conflict returns a rule with nil ID, as in `Repo.insert/2`.
  The default `:update` policy preserves administrative upsert behavior.
  """
  def upsert_rule(rule_or_scope, attrs, opts \\ [])

  def upsert_rule(%IncomingMessageRoutingRule{} = rule, attrs, opts) do
    policy = Keyword.get(opts, :on_conflict, :update)

    rule =
      if policy == :nothing do
        fields = Map.take(rule, @scope_keys ++ [:routing_mode, :configured_agent_id])

        IncomingMessageRoutingRule
        |> struct(fields)
        |> Ecto.put_meta(prefix: Ecto.get_meta(rule, :prefix))
      else
        rule
      end

    changeset = change_rule(rule, attrs)

    case policy do
      :update -> Repo.insert_or_update(changeset)
      :nothing -> Repo.insert(changeset, on_conflict: :nothing, returning: true)
      other -> {:error, {:invalid_conflict_policy, other}}
    end
  end

  def upsert_rule(scope_attrs, route_attrs, opts)
      when is_map(scope_attrs) and is_map(route_attrs) do
    RoutingWorkflowReferences.transact(fn ->
      upsert_scope_rule(scope_attrs, route_attrs, opts, Keyword.get(opts, :on_conflict, :update))
    end)
  end

  defp upsert_scope_rule(scope, attrs, opts, :nothing) do
    case list_rules(scope) do
      [%IncomingMessageRoutingRule{position: position} | _] when not is_nil(position) ->
        {:ok, %IncomingMessageRoutingRule{}}

      _ ->
        upsert_rule(%IncomingMessageRoutingRule{}, Map.merge(scope, attrs), opts)
    end
  end

  defp upsert_scope_rule(scope, attrs, opts, _policy) do
    with {:ok, rule} <- legacy_fallback(scope) do
      upsert_rule(rule || %IncomingMessageRoutingRule{}, Map.merge(scope, attrs), opts)
    end
  end

  @doc "Deletes the legacy fallback, returning `{:ok, nil}` when absent."
  def delete_rule(scope_attrs) when is_map(scope_attrs) do
    RoutingWorkflowReferences.transact(fn ->
      case legacy_fallback(scope_attrs) do
        {:ok, nil} -> {:ok, nil}
        {:ok, rule} -> delete_saved_rule(rule)
        {:error, _} = error -> error
      end
    end)
  end

  defp legacy_fallback(scope) do
    case get_rule(scope) do
      %IncomingMessageRoutingRule{condition_mode: :always} -> {:error, :authored_routing_fallback}
      rule -> {:ok, rule}
    end
  end

  @doc "Removes the selected rule and releases its condition workflow references."
  def delete_saved_rule(%IncomingMessageRoutingRule{condition_workflow_id: nil} = rule),
    do: Repo.delete(rule)

  def delete_saved_rule(%IncomingMessageRoutingRule{} = rule),
    do: RoutingWorkflowReferences.detach(rule.id, fn -> Repo.delete(rule) end)

  @doc "Clears a group's routing rules before the associated people are removed."
  def delete_person_rules(ids) do
    delete_matching_rules(where(IncomingMessageRoutingRule, [rule], rule.person_id in ^ids))
  end

  @doc "Removes ordinary and Person rules before their retrieval channel is deleted."
  def delete_retrieval_channel_rules(id) do
    delete_matching_rules(
      where(IncomingMessageRoutingRule, [rule], rule.retrieval_channel_id == ^id)
    )
  end

  defp delete_matching_rules(query) do
    RoutingWorkflowReferences.transact(fn ->
      query
      |> order_by([rule], rule.id)
      |> Repo.all()
      |> Enum.reduce_while({:ok, nil}, &delete_for_group/2)
    end)
  end

  defp delete_for_group(rule, _previous) do
    case delete_saved_rule(rule) do
      {:ok, _} -> {:cont, {:ok, nil}}
      {:error, _} = error -> {:halt, error}
    end
  end

  @doc """
  Applies routing commands in order. `write_mode: "insert_if_absent"` inserts
  without updating a concurrent winner; omitted/`"upsert"` keeps normal writes.
  Insert-only clear commands are invalid. Existing rules return a `"noop"` result.
  """
  def apply_rule_commands(rules, opts \\ [])

  def apply_rule_commands(rules, opts) when is_list(rules) do
    rules
    |> Enum.reduce_while({:ok, []}, fn rule, {:ok, acc} ->
      case apply_rule_command(rule, opts) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, results} ->
        results = Enum.reverse(results)
        {:ok, %{results: results, count: length(results)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def apply_rule_commands(_rules, _opts), do: {:error, "rules must be a list"}

  defp apply_rule_command(rule, opts) when is_map(rule) do
    with {:ok, scope} <- command_scope_attrs(rule),
         {:ok, mode} <- command_routing_mode(rule),
         {:ok, write_mode} <- command_write_mode(rule, mode) do
      case write_mode do
        :upsert ->
          persist_rule_command(scope, mode, rule, opts)

        :insert_if_absent ->
          persist_rule_command(scope, mode, rule, Keyword.put(opts, :on_conflict, :nothing))
      end
    end
  end

  defp apply_rule_command(_rule, _opts), do: {:error, "each rule must be a map"}

  defp command_write_mode(rule, mode) do
    case MapUtils.fetch(rule, :write_mode) do
      value when value in [nil, :upsert, "upsert"] ->
        {:ok, :upsert}

      value when value in [:insert_if_absent, "insert_if_absent"] and mode != :clear ->
        {:ok, :insert_if_absent}

      value ->
        {:error, "invalid write_mode #{inspect(value)} for #{mode} routing"}
    end
  end

  defp command_scope_attrs(rule) do
    scope =
      @scope_keys
      |> Enum.reduce(%{}, fn key, acc ->
        value = MapUtils.fetch(rule, key)

        case normalize_command_scope_value(key, value) do
          nil -> acc
          normalized -> Map.put(acc, key, normalized)
        end
      end)

    if Map.has_key?(scope, :topic_id) and not Map.has_key?(scope, :channel_config_id) do
      {:error, "channel_config_id is required for topic rules"}
    else
      {:ok, scope}
    end
  end

  defp normalize_command_scope_value(:topic_id, value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      topic -> topic
    end
  end

  defp normalize_command_scope_value(:topic_id, _value), do: nil
  defp normalize_command_scope_value(_key, value), do: ParseUtils.parse_optional_int(value)

  defp command_routing_mode(rule) do
    case MapUtils.fetch(rule, :routing_mode) || MapUtils.fetch(rule, :mode) do
      mode when mode in [:agent, "agent"] -> {:ok, :agent}
      mode when mode in [:none, "none"] -> {:ok, :none}
      mode when mode in [:default, "default", :clear, "clear", nil, ""] -> {:ok, :clear}
      other -> {:error, "invalid routing_mode #{inspect(other)}"}
    end
  end

  defp persist_rule_command(scope, :clear, _rule, opts) do
    case delete_rule(scope) do
      {:ok, nil} ->
        {:ok, %{status: "noop", rule: nil}}

      {:ok, %IncomingMessageRoutingRule{} = rule} ->
        {:ok, %{status: "deleted", rule: rule_payload(rule)}}

      {:error, reason} ->
        {:error, format_command_error(reason, opts)}
    end
  end

  defp persist_rule_command(scope, :none, _rule, opts) do
    persist_route(scope, %{routing_mode: :none}, opts)
  end

  defp persist_rule_command(scope, :agent, rule, opts) do
    case ParseUtils.parse_optional_int(MapUtils.fetch(rule, :configured_agent_id)) do
      nil ->
        {:error, "configured_agent_id is required for agent routing"}

      configured_agent_id ->
        persist_route(
          scope,
          %{routing_mode: :agent, configured_agent_id: configured_agent_id},
          opts
        )
    end
  end

  defp persist_route(scope, attrs, opts) do
    policy = Keyword.get(opts, :on_conflict, :update)

    case upsert_rule(scope, attrs, on_conflict: policy) do
      {:ok, %IncomingMessageRoutingRule{id: nil}} ->
        case get_rule(scope) || List.first(list_rules(scope)) do
          nil -> {:error, :routing_conflict_retry}
          existing -> {:ok, %{status: "noop", rule: rule_payload(existing)}}
        end

      {:ok, %IncomingMessageRoutingRule{} = rule} ->
        status = if policy == :nothing, do: "inserted", else: "upserted"
        {:ok, %{status: status, rule: rule_payload(rule)}}

      {:error, reason} ->
        {:error, format_command_error(reason, opts)}
    end
  end

  defp rule_payload(%IncomingMessageRoutingRule{} = rule) do
    %{
      id: rule.id,
      person_id: rule.person_id,
      channel_config_id: rule.channel_config_id,
      retrieval_channel_id: rule.retrieval_channel_id,
      topic_id: rule.topic_id,
      routing_mode: to_string(rule.routing_mode),
      configured_agent_id: rule.configured_agent_id
    }
  end

  defp format_command_error(reason, opts) do
    if Keyword.get(opts, :raw_errors, false) do
      reason
    else
      json_safe_error(reason)
    end
  end

  defp json_safe_error(%Changeset{} = changeset),
    do: Changeset.traverse_errors(changeset, &translate_error/1)

  defp json_safe_error(reason), do: inspect(reason)

  defp translate_error({message, opts}) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp translate_error(message) when is_binary(message), do: message

  @doc "Fetches the fallback at an exact scope, excluding ordered condition rules."
  def get_rule(scope_attrs) when is_map(scope_attrs) do
    IncomingMessageRoutingRule
    |> exact_scope_query(scope_attrs)
    |> where([rule], is_nil(rule.position))
    |> Repo.one()
  end

  @doc "Lists rules at the exact scope, with its fallback last."
  def list_rules(scope_attrs) when is_map(scope_attrs) do
    IncomingMessageRoutingRule
    |> exact_scope_query(scope_attrs)
    |> order_by([rule], asc_nulls_last: rule.position)
    |> Repo.all()
  end

  @doc "Counts persisted rules for each exact scope in one query."
  def count_rules(scopes) when is_list(scopes) do
    counts =
      IncomingMessageRoutingRule
      |> where(^scope_union(scopes))
      |> group_by([rule], [
        rule.person_id,
        rule.channel_config_id,
        rule.retrieval_channel_id,
        rule.topic_id
      ])
      |> select([rule], {map(rule, ^@scope_keys), count(rule.id)})
      |> Repo.all()
      |> Map.new()

    Enum.map(scopes, &%{scope: &1, count: Map.get(counts, full_scope(&1), 0)})
  end

  defp scope_union(scopes) do
    Enum.reduce(scopes, dynamic(false), fn scope, union ->
      exact = exact_scope_predicate(scope)
      dynamic(^union or ^exact)
    end)
  end

  defp full_scope(scope) do
    Map.new(@scope_keys, fn key ->
      {key, Map.get(scope, key) || Map.get(scope, Atom.to_string(key))}
    end)
  end

  defp exact_scope_predicate(scope),
    do: scope |> full_scope() |> Enum.reduce(dynamic(true), &scope_predicate/2)

  defp scope_predicate({key, nil}, predicate),
    do: dynamic([rule], ^predicate and is_nil(field(rule, ^key)))

  defp scope_predicate({key, value}, predicate),
    do: dynamic([rule], ^predicate and field(rule, ^key) == ^value)

  @doc "Resolves the most specific valid rule for an incoming message."
  def resolve(%Incoming{} = incoming, opts \\ []) do
    agent_module = Keyword.get(opts, :agent_module, Agent)

    case transient_resolution(incoming, agent_module) do
      {:ok, resolution} ->
        resolution

      :none ->
        conditional_resolution(incoming, agent_module, opts)
    end
  end

  defp conditional_resolution(incoming, agent_module, opts) do
    context = evaluation_context(Incoming.routing_facts(incoming), opts)

    incoming
    |> candidate_rules_query()
    |> Repo.all()
    |> sort_candidates(incoming)
    |> match_candidates(agent_module, context, %{})
    |> elem(0)
  end

  @doc "Explains condition evaluation without admitting, capturing, or firing an incoming message."
  def preview(incoming, facts, scope, draft, opts) do
    agent_module = Keyword.get(opts, :agent_module, Agent)
    context = evaluation_context(facts, opts)
    current = incoming |> candidate_rules_query() |> Repo.all()
    {rules, selections} = preview_rules(current, scope, draft)

    {decision, checked} =
      rules
      |> sort_candidates(incoming)
      |> match_candidates(
        agent_module,
        Map.merge(context, %{explain?: true, selections: selections}),
        %{}
      )

    {:ok, %{decision: describe_decision(decision), checked: Enum.reverse(checked)}}
  end

  defp describe_decision({:error, reason}), do: %{mode: :error, reason: reason}

  defp describe_decision(resolution) do
    resolution
    |> Map.take([:mode, :source, :configured_agent_id])
    |> Map.put(:rule_id, resolution.rule && resolution.rule.id)
  end

  defp preview_rules(current, _scope, nil), do: {current, %{}}

  defp preview_rules(current, scope, commands) do
    local_scope = full_scope(scope)
    inherited = Enum.reject(current, &(Map.take(&1, @scope_keys) == local_scope))

    drafts =
      for {%{rule: rule, attrs: attrs, condition: {mode, selection}}, index} <-
            Enum.with_index(commands, 1) do
        draft = struct!(rule, Map.merge(scope, Map.put(attrs, :condition_mode, mode)))
        {%{draft | id: rule.id || {:draft, index}}, selection}
      end

    {inherited ++ Enum.map(drafts, &elem(&1, 0)),
     Map.new(drafts, fn {rule, selection} -> {rule.id, selection} end)}
  end

  defp evaluation_context(facts, opts) do
    now = System.monotonic_time(:millisecond)
    timeout = Zaq.Config.get(:zaq, :incoming_routing_condition_timeout_ms, 500, opts)

    %{
      facts: facts,
      chat?: opts[:chat_eligibility] == true,
      actor: opts[:routing_actor],
      deadline: opts[:routing_deadline] || now + timeout,
      authorized?: opts[:authorized?],
      explain?: false,
      checked: [],
      selections: %{}
    }
  end

  defp match_candidates([], _agent_module, %{chat?: false} = context, _cache),
    do: {default_resolution(), context.checked}

  defp match_candidates([], _agent_module, context, cache) do
    case match_condition(default_condition(), context, cache) do
      {{:ok, true}, _cache} -> {default_resolution(), context.checked}
      {{:ok, false}, _cache} -> {%{default_resolution() | mode: :silent}, context.checked}
      {{:error, _} = error, _cache} -> {error, context.checked}
    end
  end

  defp match_candidates([rule | rest], agent_module, context, cache) do
    case rule_resolution(rule, agent_module) do
      {:skip, _reason} ->
        match_candidates(
          rest,
          agent_module,
          record_check(context, rule, :destination_unavailable),
          cache
        )

      resolution ->
        match_candidate(resolution, rest, agent_module, context, cache)
    end
  end

  defp match_candidate(resolution, rest, agent_module, context, cache) do
    case match_condition(rule_condition(resolution.rule, context), context, cache) do
      {{:ok, true}, _cache} ->
        {resolution, record_check(context, resolution.rule, :matched).checked}

      {{:ok, false}, cache} ->
        match_candidates(
          rest,
          agent_module,
          record_check(context, resolution.rule, :non_match),
          cache
        )

      {{:error, reason} = error, _cache} ->
        {error, record_check(context, resolution.rule, {:condition_error, reason}).checked}
    end
  end

  defp record_check(%{explain?: true} = context, rule, outcome) do
    entry = %{
      rule_id: rule.id,
      source: source(rule),
      outcome: outcome,
      scope: Map.take(rule, @scope_keys)
    }

    %{context | checked: [entry | context.checked]}
  end

  defp record_check(context, _rule, _outcome), do: context

  defp default_condition, do: {:default, :default}

  defp rule_condition(%{condition_mode: :legacy}, %{chat?: true}), do: default_condition()

  defp rule_condition(%{condition_mode: :workflow} = rule, context) do
    case Map.get(context.selections, rule.id) do
      {:build, params} -> {:build, params}
      {:link, id} -> {:preview_workflow, id}
      _ -> {rule.id, rule.condition_workflow_id}
    end
  end

  defp rule_condition(_rule, _context), do: :always

  defp match_condition(:always, _context, cache), do: {{:ok, true}, cache}

  defp match_condition({:build, params}, context, cache) do
    {RoutingConditionWorkflow.preview_builder(params, context.facts, context.deadline), cache}
  end

  defp match_condition({source, workflow_id}, context, cache) do
    key = if source == :preview_workflow, do: {:new_link, workflow_id}, else: workflow_id

    case Map.fetch(cache, key) do
      {:ok, result} ->
        {result, cache}

      :error ->
        result = evaluate_condition(source, workflow_id, context)
        {result, Map.put(cache, key, result)}
    end
  end

  defp evaluate_condition(:preview_workflow, id, context) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Workflow{} = workflow <- Repo.get(Workflow, id),
         {:ok, validated} <-
           RoutingWorkflowReferences.validate_link(
             workflow,
             &Repo.get(Workflow, &1),
             context.authorized?
           ) do
      RoutingConditionWorkflow.evaluate(workflow, validated, context.facts, nil, context.deadline)
    else
      _ -> {:error, :condition_workflow_unavailable}
    end
  end

  defp evaluate_condition(source, workflow_id, context) do
    workflows = RoutingWorkflowReferences.locked_workflows(source)
    authorized? = fn id -> allowed_in_preview?(Map.get(workflows, id), context) end

    with %Workflow{} = workflow <- find_condition(workflows, workflow_id),
         {:ok, validated} <-
           RoutingConditionWorkflow.validate(
             workflow,
             &Map.get(workflows, &1),
             authorized?
           ) do
      RoutingConditionWorkflow.evaluate(
        workflow,
        validated,
        context.facts,
        context.actor,
        context.deadline
      )
    else
      nil -> {:error, :condition_workflow_unavailable}
      {:error, _} -> {:error, :condition_workflow_changed}
    end
  end

  defp allowed_in_preview?(nil, _context), do: false
  defp allowed_in_preview?(_workflow, %{explain?: false}), do: true

  defp allowed_in_preview?(%Workflow{managed_by: owner}, _context) when not is_nil(owner),
    do: true

  defp allowed_in_preview?(workflow, context), do: context.authorized?.(workflow.id)

  defp find_condition(workflows, :default) do
    Enum.find_value(workflows, fn
      {_id, %Workflow{managed_by: :incoming_routing_default} = workflow} -> workflow
      _ -> nil
    end)
  end

  defp find_condition(workflows, id), do: Map.get(workflows, id)

  defp transient_resolution(%Incoming{} = incoming, agent_module) do
    incoming.routing_context.attributes
    |> transient_configured_agent_id()
    |> case do
      nil ->
        :none

      configured_agent_id ->
        case agent_module.get_conversation_enabled_agent(configured_agent_id) do
          {:ok, _agent} ->
            {:ok,
             %{
               mode: :agent,
               source: :incoming,
               rule: nil,
               configured_agent_id: configured_agent_id
             }}

          {:error, _reason} ->
            :none
        end
    end
  end

  defp transient_configured_agent_id(attributes) when is_map(attributes) do
    attributes
    |> Map.get("configured_agent_id")
    |> case do
      id when is_integer(id) and id > 0 -> id
      id when is_binary(id) -> parse_positive_int(id)
      _ -> nil
    end
  end

  defp transient_configured_agent_id(_attributes), do: nil

  defp parse_positive_int(value) do
    case Integer.parse(String.trim(value)) do
      {id, ""} when id > 0 -> id
      _ -> nil
    end
  end

  defp exact_scope_query(query, scope_attrs) do
    where(query, ^exact_scope_predicate(scope_attrs))
  end

  defp candidate_rules_query(%Incoming{} = incoming) do
    person_id = Incoming.person_id(incoming)
    context = incoming.routing_context

    IncomingMessageRoutingRule
    |> maybe_person_query(person_id)
    |> maybe_scope_query(:channel_config_id, context.channel_config_id)
    |> maybe_scope_query(:retrieval_channel_id, context.retrieval_channel_id)
    |> maybe_scope_query(:topic_id, context.topic_id)
  end

  defp maybe_person_query(query, nil), do: where(query, [r], is_nil(r.person_id))

  defp maybe_person_query(query, person_id),
    do: where(query, [r], is_nil(r.person_id) or r.person_id == ^person_id)

  defp maybe_scope_query(query, field, nil), do: where(query, [r], is_nil(field(r, ^field)))

  defp maybe_scope_query(query, field, value),
    do: where(query, [r], is_nil(field(r, ^field)) or field(r, ^field) == ^value)

  defp sort_candidates(rules, %Incoming{} = incoming) do
    Enum.sort_by(rules, &{precedence(&1, incoming), is_nil(&1.position), &1.position, &1.id})
  end

  defp precedence(%IncomingMessageRoutingRule{person_id: person_id} = rule, _incoming) do
    person_offset = if person_id, do: 0, else: 10

    person_offset +
      cond do
        rule.retrieval_channel_id -> 1
        rule.topic_id -> 2
        rule.channel_config_id -> 3
        true -> 4
      end
  end

  defp rule_resolution(%IncomingMessageRoutingRule{routing_mode: :none} = rule, _agent_module) do
    %{mode: :none, source: source(rule), rule: rule, configured_agent_id: nil}
  end

  defp rule_resolution(%IncomingMessageRoutingRule{routing_mode: :agent} = rule, agent_module) do
    case agent_module.get_conversation_enabled_agent(rule.configured_agent_id) do
      {:ok, _agent} ->
        %{
          mode: :agent,
          source: source(rule),
          rule: rule,
          configured_agent_id: rule.configured_agent_id
        }

      {:error, reason} ->
        {:skip, reason}
    end
  end

  defp source(%IncomingMessageRoutingRule{retrieval_channel_id: id, person_id: person_id})
       when not is_nil(id),
       do: scoped_source(person_id, :channel)

  defp source(%IncomingMessageRoutingRule{topic_id: id, person_id: person_id})
       when not is_nil(id),
       do: scoped_source(person_id, :topic)

  defp source(%IncomingMessageRoutingRule{channel_config_id: id, person_id: person_id})
       when not is_nil(id),
       do: scoped_source(person_id, :provider)

  defp source(%IncomingMessageRoutingRule{person_id: person_id}),
    do: scoped_source(person_id, :global)

  defp scoped_source(nil, source), do: source
  defp scoped_source(_person_id, :channel), do: :person_channel
  defp scoped_source(_person_id, :topic), do: :person_topic
  defp scoped_source(_person_id, :provider), do: :person_provider
  defp scoped_source(_person_id, :global), do: :person_global

  defp default_resolution do
    %{mode: :none, source: :no_matching_rule, rule: nil, configured_agent_id: nil}
  end

  @doc "Returns the coordinates that identify an exact routing scope."
  def scope_keys, do: @scope_keys
end
