defmodule Zaq.Engine.RoutingRuleSettings do
  @moduledoc """
  Versioned exact-scope routing configuration for Back Office administration.

  A save replaces the ordered list atomically. Stable rule IDs belong to one
  scope, and omitted rows are removed along with their workflow references.
  Person connector scopes require a saved receiving link.
  """

  import Ecto.Query

  alias Zaq.Accounts.{BOActor, Person, PersonChannel}
  alias Zaq.Agent
  alias Zaq.Channels.Bridge

  alias Zaq.Engine.{
    ChannelConfig,
    IncomingMessageRouting,
    IncomingMessageRoutingRule,
    RoutingConditionWorkflow,
    RoutingWorkflowReferences
  }

  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.{Event, Permissions, Repo}
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Utils.ParseUtils

  @rule_keys ~w(id routing_mode configured_agent_id condition)a
  @destination_keys [:routing_mode, :configured_agent_id]
  @max_rules IncomingMessageRoutingRule.scope_limit()

  defp authorize(%Event{actor: actor, opts: opts}) do
    with true <- opts[:confidential] == true,
         {:ok, %{role: %{name: role}}} <- BOActor.current_admin(actor) do
      {:ok, workflow_principal(role, actor)}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp workflow_principal("super_admin", _actor), do: :super_admin

  defp workflow_principal("admin", actor) do
    case ExecutionActor.identity(actor) do
      {:ok, {:person, id}} -> Repo.get(Person, id)
      _ -> nil
    end
  end

  defp workflow_access(:super_admin), do: fn _id -> true end
  defp workflow_access(nil), do: fn _id -> false end
  defp workflow_access(person), do: fn id -> Permissions.can?(person, :run, {"workflow", id}) end

  @doc "Applies one explicitly selected and authorized routing write operation."
  def write(%Event{request: request} = event) when is_map(request) do
    case request |> Map.take([:operation, "operation"]) |> fields([:operation]) do
      {:ok, %{operation: operation}} -> write_operation(operation, event)
      _ -> {:error, :invalid_routing_request}
    end
  end

  def write(_event), do: {:error, :invalid_routing_request}

  defp write_operation(operation, event) when operation in [:replace_scope, "replace_scope"],
    do: replace_scope(event)

  defp write_operation(operation, event) when operation in [:upsert_fallback, "upsert_fallback"],
    do: write_fallbacks(event)

  defp write_operation(operation, event)
       when operation in [:insert_if_absent, "insert_if_absent"],
       do: initialize_global_fallback(event)

  defp write_operation(_, _event), do: {:error, :invalid_routing_request}

  defp write_fallbacks(%Event{request: request} = event) do
    with :ok <- authorize_fallback_write(event),
         {:ok, %{rules: rules}} when is_list(rules) <- fields(request, [:operation, :rules]),
         {:ok, commands} <- fallback_commands(rules) do
      IncomingMessageRouting.apply_fallbacks(commands)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_routing_request}
    end
  end

  defp authorize_fallback_write(%Event{opts: opts} = event) do
    if opts[:confidential] == true and opts[:skip_permissions] == true do
      :ok
    else
      with {:ok, _principal} <- authorize(event), do: :ok
    end
  end

  defp fallback_commands(rules) do
    rules
    |> Enum.reduce_while({:ok, []}, fn rule, {:ok, commands} ->
      case fallback_command(rule) do
        {:ok, command} -> {:cont, {:ok, [command | commands]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, commands} -> {:ok, Enum.reverse(commands)}
      {:error, _} = error -> error
    end
  end

  defp fallback_command(rule) when is_map(rule) do
    scope_keys = IncomingMessageRouting.scope_keys()

    with {:ok, attrs} <- fields(rule, scope_keys ++ @destination_keys),
         {:ok, scope} <- attrs |> Map.take(scope_keys) |> normalized_scope(),
         {:ok, destination} <- fallback_destination(attrs) do
      {:ok, {scope, destination}}
    end
  end

  defp fallback_command(_rule), do: {:error, :invalid_routing_request}

  defp fallback_destination(%{routing_mode: mode}) when mode in [:clear, "clear"],
    do: {:ok, %{routing_mode: :clear}}

  defp fallback_destination(attrs), do: destination(attrs)

  defp initialize_global_fallback(%Event{
         actor: %{kind: :system, subject: "user-portal-provisioner"},
         opts: opts,
         request: request
       }) do
    with true <- opts[:confidential] == true,
         {:ok, %{configured_agent_id: configured_agent_id}} <-
           fields(request, [:operation, :configured_agent_id]),
         {:ok, id} <- positive_id(configured_agent_id) do
      IncomingMessageRouting.initialize_global_fallback(id)
    else
      false -> {:error, :unauthorized}
      _ -> {:error, :invalid_routing_request}
    end
  end

  defp initialize_global_fallback(_event), do: {:error, :unauthorized}

  defp replace_scope(%Event{request: request} = event) do
    with {:ok, principal} <- authorize(event),
         {:ok, %{scope: raw_scope, revision: revision, rules: rules}} <-
           fields(request, [:operation, :scope, :revision, :rules]),
         true <- is_binary(revision) and is_list(rules) and length(rules) <= @max_rules,
         {:ok, scope} <- normalized_scope(raw_scope) do
      authorized? = workflow_access(principal)

      RoutingWorkflowReferences.transact(fn ->
        save_locked(scope, revision, rules, authorized?)
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_routing_request}
    end
  end

  @doc "Previews the same ordered resolution on synthetic facts and an optional unsaved list."
  def preview(%Event{request: request} = event) when is_map(request) do
    with {:ok, principal} <- authorize(event),
         {:ok, scope} <- scope(field(request, :scope)),
         facts when is_map(facts) <- field(request, :facts),
         {:ok, draft} <- preview_commands(scope, request) do
      authorized? = workflow_access(principal)

      case prepare_preview_draft(scope, draft, authorized?, []) do
        {:ok, prepared} ->
          IncomingMessageRouting.preview(
            preview_incoming(scope),
            facts,
            scope,
            prepared,
            authorized?: authorized?,
            chat_eligibility: field(request, :chat) == true
          )

        {:error, reason} ->
          {:ok, %{decision: %{mode: :error, reason: reason}, checked: []}}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_routing_request}
    end
  end

  def preview(_event), do: {:error, :invalid_routing_request}

  defp preview_commands(scope, request) do
    case field(request, :rules) do
      nil ->
        {:ok, nil}

      input when is_list(input) and length(input) <= @max_rules ->
        with {:ok, _current, commands} <-
               prepare_commands(scope, field(request, :revision), input),
             do: {:ok, commands}

      _ ->
        {:error, :invalid_routing_request}
    end
  end

  defp prepare_preview_draft(_scope, nil, _authorized?, []), do: {:ok, nil}

  defp prepare_preview_draft(_scope, [], _authorized?, prepared),
    do: {:ok, Enum.reverse(prepared)}

  defp prepare_preview_draft(scope, [command | rest], authorized?, prepared) do
    with {:ok, command} <- prepare_preview_command(scope, command, authorized?) do
      prepare_preview_draft(scope, rest, authorized?, [command | prepared])
    end
  end

  defp prepare_preview_command(scope, %{condition: {_, selection}} = command, authorized?) do
    with {:ok, workflow_id, prepared} <- prepare_preview_condition(selection, authorized?) do
      attrs = rule_attrs(scope, command, workflow_id)

      case IncomingMessageRouting.change_rule(command.rule, attrs) do
        %{valid?: true} -> {:ok, Map.put(command, :prepared, prepared)}
        _ -> {:error, :invalid_routing_destination}
      end
    end
  end

  defp prepare_preview_condition({:keep, nil}, _authorized?), do: {:ok, nil, nil}

  defp prepare_preview_condition({:build, params}, _authorized?) do
    with {:ok, workflow, validated} <- RoutingConditionWorkflow.prepare_builder(params),
         do: {:ok, workflow.id, {:draft, workflow, validated}}
  end

  defp prepare_preview_condition({:link, id}, authorized?) do
    with {:ok, workflow, validated} <- RoutingWorkflowReferences.prepare_link(id, authorized?),
         do: {:ok, workflow.id, {:link, workflow, validated}}
  end

  defp prepare_preview_condition({:keep, id}, authorized?) do
    case Repo.get(Workflow, id) do
      %Workflow{} = workflow ->
        with {:ok, _validated} <-
               RoutingWorkflowReferences.validate_kept_link(
                 workflow,
                 keep_access(workflow, authorized?)
               ),
             do: {:ok, id, nil}

      nil ->
        {:error, :condition_workflow_not_found}
    end
  end

  defp preview_incoming(scope) do
    person = if scope[:person_id], do: %{id: scope[:person_id]}

    Incoming.new(%{
      content: "",
      channel_id: "preview",
      provider: :web,
      person: person,
      routing_context: Map.delete(scope, :person_id)
    })
  end

  @doc "Reads counts or one ordered scope for the authenticated configuration UI."
  def read(%Event{request: request} = event) do
    with {:ok, principal} <- authorize(event) do
      read_operation(request, principal)
    end
  end

  defp read_operation(%{operation: :counts, scopes: scopes}, _user)
       when is_list(scopes) and length(scopes) <= 100 do
    scopes
    |> Enum.reduce_while({:ok, []}, fn input, {:ok, acc} ->
      case normalized_scope(input) do
        {:ok, scope} -> {:cont, {:ok, [scope | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> scope_counts()
  end

  defp read_operation(%{operation: :scope, scope: raw_scope} = request, principal) do
    with {:ok, scope} <- scope(raw_scope),
         {:ok, offset} <- workflow_offset(request[:workflow_offset]) do
      rules = IncomingMessageRouting.list_rules(scope)
      agents = Enum.map(Agent.list_conversation_enabled_agents(), &Map.take(&1, [:id, :name]))

      {:ok,
       %{
         scope: scope,
         revision: revision(scope, rules),
         count: length(rules),
         rule_limit: @max_rules,
         rules:
           serialize_rules(
             rules,
             batched_workflow_access(principal, Enum.map(rules, & &1.condition_workflow_id))
           ),
         agents: agents,
         fact_catalog: RoutingConditionWorkflow.fact_catalog(),
         workflows: workflow_choices(offset, principal)
       }}
    end
  end

  defp read_operation(_, _), do: {:error, :invalid_routing_request}

  defp scope_counts({:ok, scopes}),
    do: {:ok, IncomingMessageRouting.count_rules(Enum.reverse(scopes))}

  defp scope_counts(error), do: error

  defp workflow_offset(nil), do: {:ok, 0}
  defp workflow_offset(offset) when is_integer(offset) and offset in 0..10_000, do: {:ok, offset}
  defp workflow_offset(_), do: {:error, :invalid_routing_request}

  defp workflow_choices(offset, principal) do
    entries =
      Repo.all(
        from workflow in Workflow,
          where: workflow.status == "active" and is_nil(workflow.managed_by),
          order_by: [workflow.name, workflow.id],
          offset: ^offset,
          limit: 51
      )

    {page, remaining} = Enum.split(entries, 50)

    %{
      entries: eligible_choices(page, principal),
      next_offset: if(remaining != [], do: offset + 50)
    }
  end

  defp eligible_choices([], _principal), do: []
  defp eligible_choices(_page, nil), do: []

  defp eligible_choices(page, principal) do
    definitions = RoutingConditionWorkflow.load_dependencies(page)
    authorized? = batched_workflow_access(principal, Map.keys(definitions))

    owned_ids =
      definitions
      |> Enum.flat_map(fn
        {id, %Workflow{locked: true}} -> [id]
        _ -> []
      end)
      |> RoutingWorkflowReferences.owned_workflow_ids()

    for workflow <- page,
        match?(
          {:ok, _},
          RoutingWorkflowReferences.validate_link(
            workflow,
            &Map.get(definitions, &1),
            authorized?,
            fn _ids -> owned_ids end
          )
        ),
        do: %{id: workflow.id, name: workflow.name}
  end

  defp batched_workflow_access(%Person{} = person, ids) do
    access = Permissions.access(person, :run)

    grants =
      ids
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(&{{"workflow", &1}, []})
      |> Permissions.list_effective_many()
      |> Map.new()

    fn id -> Permissions.grants_allow?(Map.get(grants, {"workflow", id}, []), access) end
  end

  defp batched_workflow_access(principal, _ids), do: workflow_access(principal)

  defp serialize_rules(rules, authorized?) do
    for rule <- Repo.preload(rules, :condition_workflow) do
      rule
      |> Map.take([:id, :routing_mode, :configured_agent_id, :position, :condition_mode])
      |> Map.put(:condition, serialize_condition(rule, authorized?))
    end
  end

  defp serialize_condition(%{condition_mode: :legacy}, _), do: %{mode: :legacy}
  defp serialize_condition(%{condition_mode: :always}, _), do: %{mode: :always}

  defp serialize_condition(
         %{condition_workflow: %Workflow{managed_by: :incoming_routing, nodes: [node]}},
         _authorized?
       ),
       do: %{mode: :builder, params: Map.take(node.params, ["match", "conditions", "input"])}

  defp serialize_condition(%{condition_workflow: %Workflow{id: id, name: name}}, authorized?) do
    if authorized?.(id), do: %{mode: :workflow, id: id, name: name}, else: %{mode: :restricted}
  end

  defp serialize_condition(_rule, _authorized?), do: %{mode: :unavailable}

  defp scope(input) do
    with {:ok, scope} <- normalized_scope(input),
         :ok <- check_scope(scope) do
      {:ok, scope}
    end
  end

  defp normalized_scope(input) when is_map(input) and not is_struct(input) do
    with {:ok, input} <- fields(input, IncomingMessageRouting.scope_keys()),
         {:ok, scope} <- parse_scope(input) do
      case IncomingMessageRoutingRule.validate_scope_shape(scope) do
        :ok -> {:ok, scope}
        {:error, _} -> {:error, :invalid_routing_scope}
      end
    end
  end

  defp normalized_scope(_), do: {:error, :invalid_routing_scope}

  @doc "Returns the exact-scope revision used for compare-and-save."
  def revision(scope, rules) do
    state =
      Enum.map(
        rules,
        &Map.take(&1, @rule_keys ++ ~w(condition_mode condition_workflow_id position)a)
      )

    :crypto.hash(:sha256, :erlang.term_to_binary({scope, state}, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  defp parse_scope(input) do
    Enum.reduce_while(input, {:ok, %{}}, fn {key, value}, {:ok, scope} ->
      case coordinate(key, value) do
        {:ok, nil} -> {:cont, {:ok, scope}}
        {:ok, value} -> {:cont, {:ok, Map.put(scope, key, value)}}
        :error -> {:halt, {:error, :invalid_routing_scope}}
      end
    end)
  end

  defp coordinate(_key, nil), do: {:ok, nil}

  defp coordinate(:topic_id, value) when is_binary(value) and byte_size(value) in 1..255 do
    case String.trim(value) do
      "" -> :error
      topic -> {:ok, topic}
    end
  end

  defp coordinate(:topic_id, _), do: :error
  defp coordinate(_key, value), do: positive_id(value)

  defp check_scope(scope, lock_link? \\ false)

  defp check_scope(%{channel_config_id: connector} = scope, lock_link?) do
    with %ChannelConfig{} = config <- receiving_connector(connector, lock_link?),
         %{incoming?: true, topics: topics} <- Bridge.incoming_routing(config),
         true <- is_nil(scope[:topic_id]) or scope[:topic_id] in topics,
         true <-
           IncomingMessageRoutingRule.retrieval_belongs_to_connector?(
             scope[:retrieval_channel_id],
             connector,
             Repo,
             []
           ),
         true <- person_channel_target?(scope, connector, lock_link?) do
      :ok
    else
      _ -> {:error, :invalid_routing_scope}
    end
  end

  defp check_scope(%{person_id: person_id}, _lock_link?) do
    if Repo.get(Person, person_id), do: :ok, else: {:error, :invalid_routing_scope}
  end

  defp check_scope(_scope, _lock_link?), do: :ok

  defp receiving_connector(id, lock?) do
    query =
      from config in ChannelConfig,
        where: config.kind == "retrieval" and is_nil(config.archived_at)

    query = if lock?, do: lock(query, "FOR SHARE"), else: query
    Repo.get(query, id)
  end

  defp person_channel_target?(%{person_id: person_id}, connector, lock_link?),
    do: saved_person_link?(person_id, connector, lock_link?)

  defp person_channel_target?(_scope, _config, _lock_link?), do: true

  defp saved_person_link?(person_id, connector, lock_link?) do
    query =
      from link in PersonChannel,
        where: link.person_id == ^person_id and link.channel_config_id == ^connector,
        select: link.id,
        limit: 1

    query = if lock_link?, do: lock(query, "FOR SHARE"), else: query
    not is_nil(Repo.one(query))
  end

  defp save_locked(scope, expected, input, authorized?) do
    with :ok <- check_scope(scope, true),
         {:ok, current, commands} <- prepare_commands(scope, expected, input),
         :ok <- remove_omitted(current, commands),
         :ok <- stage_positions(current, commands),
         :ok <- persist_commands(scope, commands, authorized?) do
      saved = IncomingMessageRouting.list_rules(scope)
      {:ok, %{scope: scope, rules: saved, revision: revision(scope, saved), count: length(saved)}}
    end
  end

  defp prepare_commands(scope, expected, input) when is_binary(expected) do
    current = IncomingMessageRouting.list_rules(scope)

    with :ok <- check_revision(scope, current, expected),
         {:ok, commands} <- commands(input, current) do
      {:ok, current, commands}
    end
  end

  defp prepare_commands(_scope, _expected, _input), do: {:error, :invalid_routing_request}

  defp check_revision(scope, current, expected) do
    if revision(scope, current) == expected, do: :ok, else: {:error, :stale_routing_rules}
  end

  defp commands(input, current) do
    existing = Map.new(current, &{&1.id, &1})

    result =
      input
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, []}, fn {raw, index}, {:ok, items} ->
        case command(raw, existing, index) do
          {:ok, item} -> {:cont, {:ok, [item | items]}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, reversed} <- result do
      validate_order(Enum.reverse(reversed))
    end
  end

  defp command(raw, existing, index) when is_map(raw) do
    with {:ok, attrs} <- fields(raw, @rule_keys),
         {:ok, rule} <- existing_rule(existing, attrs[:id]),
         {:ok, destination} <- destination(attrs),
         {:ok, condition} <- condition(attrs[:condition], rule) do
      position = if elem(condition, 0) == :workflow, do: index
      {:ok, %{rule: rule, attrs: Map.put(destination, :position, position), condition: condition}}
    end
  end

  defp command(_, _, _), do: {:error, :invalid_routing_request}

  defp existing_rule(_existing, nil), do: {:ok, %IncomingMessageRoutingRule{}}

  defp existing_rule(existing, id) do
    with {:ok, id} <- positive_id(id),
         {:ok, rule} <- Map.fetch(existing, id) do
      {:ok, rule}
    else
      :error -> {:error, :routing_rule_outside_scope}
    end
  end

  defp destination(%{routing_mode: mode} = attrs) when mode in [:agent, "agent"] do
    case positive_id(attrs[:configured_agent_id]) do
      {:ok, id} -> {:ok, %{routing_mode: :agent, configured_agent_id: id}}
      :error -> {:error, :invalid_routing_destination}
    end
  end

  defp destination(%{routing_mode: mode}) when mode in [:none, "none"],
    do: {:ok, %{routing_mode: :none, configured_agent_id: nil}}

  defp destination(_), do: {:error, :invalid_routing_destination}

  defp condition(mode, %{id: id} = rule) when mode in ["keep", :keep] and not is_nil(id),
    do: {:ok, {rule.condition_mode, {:keep, rule.condition_workflow_id}}}

  defp condition(mode, _rule) when mode in ["always", :always], do: {:ok, {:always, {:keep, nil}}}

  defp condition(input, _rule) when is_map(input) do
    with {:ok, input} <- fields(input, [:mode, :workflow_id, :params]) do
      workflow_condition(input)
    end
  end

  defp condition(_, _), do: {:error, :invalid_routing_condition}

  defp workflow_condition(input) do
    case {input[:mode], input[:workflow_id], input[:params]} do
      {mode, id, nil} when mode in [:workflow, "workflow"] and is_binary(id) ->
        {:ok, {:workflow, {:link, id}}}

      {mode, nil, params} when mode in [:builder, "builder"] and is_map(params) ->
        {:ok, {:workflow, {:build, params}}}

      _ ->
        {:error, :invalid_routing_condition}
    end
  end

  defp validate_order(commands) do
    ids = Enum.flat_map(commands, fn command -> List.wrap(command.rule.id) end)

    case {Enum.uniq(ids) == ids, Enum.split_while(commands, &is_integer(&1.attrs.position))} do
      {true, {_ordered, tail}} when length(tail) <= 1 -> {:ok, commands}
      _ -> {:error, :invalid_routing_order}
    end
  end

  defp remove_omitted(current, commands) do
    kept = MapSet.new(commands, & &1.rule.id)

    current
    |> Enum.reject(&MapSet.member?(kept, &1.id))
    |> each(&IncomingMessageRouting.delete_saved_rule/1)
  end

  # Stage only moving positions outside the occupied and requested ranges, so
  # swaps preserve rule identity even with an immediate unique constraint.
  defp stage_positions(current, commands) do
    used = MapSet.new(current, & &1.position)
    temporary = Stream.reject((@max_rules + 1)..2_147_483_647, &MapSet.member?(used, &1))

    moving =
      Enum.filter(
        commands,
        &(is_integer(&1.rule.position) and &1.rule.position != &1.attrs.position)
      )

    Enum.zip(moving, temporary)
    |> each(fn {command, position} ->
      command.rule |> Ecto.Changeset.change(position: position) |> Repo.update()
    end)
  end

  defp persist_commands(scope, commands, authorized?) do
    # Move the old fallback out of its slot before creating a replacement.
    commands
    |> Enum.sort_by(&is_nil(&1.attrs.position))
    |> each(&persist_command(scope, &1, authorized?))
  end

  defp persist_command(
         scope,
         %{rule: rule, condition: {_, selection}} = command,
         authorized?
       ) do
    with {:ok, workflow_id} <- select_workflow(selection),
         {:ok, saved} <-
           IncomingMessageRouting.upsert_rule(rule, rule_attrs(scope, command, workflow_id)) do
      update_references(rule, saved, selection, authorized?)
    end
  end

  defp rule_attrs(scope, %{attrs: attrs, condition: {mode, _}}, workflow_id) do
    scope
    |> Map.merge(attrs)
    |> Map.merge(%{condition_mode: mode, condition_workflow_id: workflow_id})
  end

  defp select_workflow({:keep, id}), do: {:ok, id}

  defp select_workflow({:link, id}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Workflow{managed_by: nil} <- Repo.get(Workflow, id) do
      {:ok, id}
    else
      _ -> {:error, :condition_workflow_not_found}
    end
  end

  defp select_workflow({:build, params}) do
    with {:ok, workflow} <-
           RoutingConditionWorkflow.create_managed("Incoming routing condition", params),
         do: {:ok, workflow.id}
  end

  defp update_references(
         %{condition_workflow_id: old},
         %{id: id, condition_workflow_id: nil},
         _selection,
         _authorized?
       )
       when not is_nil(old),
       do: RoutingWorkflowReferences.detach(id, fn -> {:ok, nil} end)

  defp update_references(_old, %{condition_workflow_id: nil}, _selection, _authorized?),
    do: {:ok, nil}

  defp update_references(
         _old,
         %{id: id, condition_workflow_id: workflow},
         {:build, _},
         _authorized?
       ),
       do: RoutingWorkflowReferences.attach(id, workflow, &(&1 == workflow))

  defp update_references(
         _old,
         %{id: id, condition_workflow_id: workflow},
         {:keep, workflow},
         authorized?
       ) do
    allowed? = keep_access(Repo.get(Workflow, workflow), authorized?)
    RoutingWorkflowReferences.attach(id, workflow, allowed?)
  end

  defp update_references(
         _old,
         %{id: id, condition_workflow_id: workflow},
         {:link, _},
         authorized?
       ),
       do: RoutingWorkflowReferences.attach(id, workflow, authorized?, new_link: true)

  defp keep_access(%Workflow{managed_by: :incoming_routing, id: id}, _authorized?),
    do: &(&1 == id)

  defp keep_access(_workflow, authorized?), do: authorized?

  defp each(items, call) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case call.(item) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp fields(input, keys) do
    normalized =
      for key <- keys,
          Map.has_key?(input, key) or Map.has_key?(input, Atom.to_string(key)),
          into: %{} do
        {key, field(input, key)}
      end

    if map_size(normalized) == map_size(input),
      do: {:ok, normalized},
      else: {:error, :invalid_routing_request}
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp positive_id(value) do
    case ParseUtils.parse_int_strict(value) do
      {:ok, id} when id in 1..9_223_372_036_854_775_807 -> {:ok, id}
      _ -> :error
    end
  end
end
