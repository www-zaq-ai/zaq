defmodule Zaq.Engine.RoutingConditionWorkflow do
  @moduledoc """
  Validates and evaluates saved workflows used as incoming routing conditions.

  Callers supply authorization and definition lookup. The resulting dependency
  IDs are needed for locking; validation itself does not change or run workflows.
  """

  import Ecto.Query

  alias Zaq.Agent.Tools.Workflow.Condition
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.{Composition, Step.Node, Workflow}
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Repo

  @condition_modules [inspect(Condition), Atom.to_string(Condition)]
  @max_graph_size 64
  @scalar_operators [
    {"eq", :fact},
    {"neq", :fact},
    {"in", :facts},
    {"empty", :presence},
    {"not_empty", :presence}
  ]
  @list_operators [
    {"contains", :string},
    {"empty", :presence},
    {"not_empty", :presence},
    {"eq", :fact},
    {"neq", :fact}
  ]

  @doc "Returns each fact's type and available routing operators for authoring."
  def fact_catalog do
    Map.new(Incoming.routing_fact_types(), fn {field, type} ->
      {field, %{type: type, operators: Enum.map(operator_kinds(type), &elem(&1, 0))}}
    end)
  end

  defp operator_kinds(:string_list), do: @list_operators
  defp operator_kinds(_type), do: @scalar_operators

  @doc "Saves one routing-owned Condition for a rule being written by trusted Engine code."
  @spec create_managed(String.t(), map()) :: {:ok, Workflow.t()} | {:error, term()}
  def create_managed(name, params) when is_binary(name) and is_map(params) do
    with {:ok, definition} <- managed_definition(name, params) do
      Workflows.create_managed_workflow(definition, :incoming_routing)
    end
  end

  @doc "Validates an unsaved builder definition and prepares its ephemeral execution snapshot."
  def prepare_builder(params) do
    with {:ok, definition} <- managed_definition("Incoming routing condition", params),
         {:ok, workflow} <- draft_workflow(definition) do
      {:ok, workflow, %{workflow_id: workflow.id, snapshot: Workflows.serialize_steps(workflow)}}
    end
  end

  defp draft_workflow(definition) do
    %Workflow{id: Ecto.UUID.generate(), managed_by: :incoming_routing}
    |> Workflow.changeset(definition)
    |> Ecto.Changeset.apply_action(:insert)
    |> case do
      {:ok, workflow} -> {:ok, workflow}
      {:error, _changeset} -> {:error, :condition_workflow_unavailable}
    end
  end

  defp managed_definition(name, params) do
    node = %{
      "name" => "eligible",
      "index" => 0,
      "type" => "action",
      "module" => inspect(Condition),
      "params" => Map.put(params, "on_fail", "continue")
    }

    with :ok <- validate_step(node) do
      {:ok, %{"name" => name, "status" => "active", "nodes" => [node], "edges" => []}}
    end
  end

  @doc "Loads a page of candidate graphs in bounded frontiers for in-memory validation."
  def load_dependencies(workflows) do
    definitions = Map.new(workflows, &{&1.id, &1})
    frontiers = Enum.map(workflows, &{[&1.id], MapSet.new(), @max_graph_size})
    load_frontiers(frontiers, definitions)
  end

  defp load_frontiers([], definitions), do: definitions

  defp load_frontiers(frontiers, definitions) do
    missing =
      frontiers
      |> Enum.flat_map(fn {ids, _seen, _budget} -> ids end)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(definitions, &1))

    definitions = Map.merge(definitions, fetch_definitions(missing))

    frontiers =
      Enum.flat_map(frontiers, fn frontier ->
        case advance_frontier(frontier, definitions) do
          {[_ | _], _, _} = next -> [next]
          _ -> []
        end
      end)

    load_frontiers(frontiers, definitions)
  end

  defp fetch_definitions([]), do: %{}

  defp fetch_definitions(ids) do
    workflows =
      Repo.all(from workflow in Workflow, where: workflow.id in ^ids)
      |> Map.new(&{&1.id, &1})

    Map.new(ids, &{&1, Map.get(workflows, &1)})
  end

  defp advance_frontier({ids, seen, budget}, definitions) do
    seen = Enum.reduce(ids, seen, &MapSet.put(&2, &1))

    Enum.reduce_while(ids, {MapSet.new(), budget}, fn id, {refs, remaining} ->
      with %Workflow{status: "active", managed_by: nil, nodes: nodes, edges: edges} <-
             Map.get(definitions, id),
           {:ok, remaining} <- consume_budget(nodes || [], edges || [], remaining) do
        {:cont, {collect_frontier_refs(nodes || [], refs, seen), remaining}}
      else
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      {refs, remaining} ->
        if MapSet.size(refs) <= remaining, do: {MapSet.to_list(refs), seen, remaining}

      :invalid ->
        nil
    end
  end

  defp collect_frontier_refs(nodes, refs, seen) do
    for %Node{type: "workflow", params: %{"workflow_ref" => ref}} <- nodes,
        {:ok, id} <- [Ecto.UUID.cast(ref)],
        not MapSet.member?(seen, id),
        into: refs,
        do: id
  end

  @doc "Validates the workflow and all referenced definitions against the routing contract."
  @spec validate(Workflow.t(), (String.t() -> Workflow.t() | nil), (String.t() -> boolean())) ::
          {:ok,
           %{
             workflow_id: String.t(),
             workflow_ids: [String.t()],
             locked_workflow_ids: [String.t()],
             snapshot: Composition.snapshot()
           }}
          | {:error, term()}
  def validate(%Workflow{} = workflow, lookup, authorized?) do
    with {:ok, definitions, _remaining} <-
           collect(workflow, lookup, authorized?, %{}, MapSet.new(), @max_graph_size),
         {:ok, graph} <-
           Composition.expand_and_validate(
             definitions[workflow.id].graph,
             &fetch_snapshot(definitions, &1)
           ),
         :ok <- validate_graph(graph) do
      {:ok,
       %{
         workflow_id: workflow.id,
         workflow_ids: definitions |> Map.keys() |> Enum.sort(),
         locked_workflow_ids: for({id, %{locked?: true}} <- definitions, do: id),
         snapshot: graph
       }}
    end
  end

  @doc "Evaluates the validated graph using the remainder of an absolute monotonic routing deadline."
  @spec evaluate(Workflow.t(), map(), map(), map() | nil, integer(), map() | nil) ::
          {:ok, boolean()} | {:error, atom()}
  def evaluate(workflow, validation, facts, actor, deadline, definitions \\ nil)

  def evaluate(
        %Workflow{id: id} = workflow,
        %{workflow_id: id, snapshot: snapshot},
        facts,
        actor,
        deadline,
        definitions
      )
      when is_map(facts) and is_integer(deadline) do
    with {:ok, _remaining} <- remaining_budget(deadline),
         {:ok, actor} <- validate_actor(actor) do
      source = Event.new(%{}, :engine, actor: actor, assigns: %{"input" => routing_input(facts)})

      case create_condition_run(workflow, source, definitions) do
        {:ok, run} -> start_validated_run(run, snapshot, deadline)
        {:error, _} -> {:error, :condition_workflow_unavailable}
      end
    end
  end

  def evaluate(_workflow, _validation, _facts, _actor, _deadline, _definitions),
    do: {:error, :condition_workflow_changed}

  defp create_condition_run(workflow, source, nil),
    do: Workflows.create_run(workflow, source, %{}, mode: :ephemeral, audit_destination: :none)

  defp create_condition_run(workflow, source, definitions),
    do: Workflows.create_ephemeral_run_from_definitions(workflow, source, definitions)

  defp validate_actor(nil), do: {:ok, nil}
  defp validate_actor(actor), do: ExecutionActor.validate(actor)

  defp routing_input(facts) do
    for {field, type} <- Incoming.routing_fact_types(),
        value <- [Map.get(facts, field)],
        fact_value?(type, value),
        into: %{} do
      {field, value}
    end
  end

  defp start_validated_run(run, snapshot, deadline) do
    with :ok <- verify_snapshot(run.steps_snapshot, snapshot),
         {:ok, remaining} <- remaining_budget(deadline) do
      result = Workflows.start_run(run, return: :output, timeout_ms: remaining)

      with {:ok, passed} <- condition_result(result),
           {:ok, _remaining} <- remaining_budget(deadline) do
        {:ok, passed}
      end
    else
      {:error, _} = error ->
        Workflows.cancel_run(run)
        error
    end
  end

  defp verify_snapshot(snapshot, snapshot), do: :ok
  defp verify_snapshot(_actual, _expected), do: {:error, :condition_workflow_changed}

  defp remaining_budget(deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining > 0, do: {:ok, remaining}, else: {:error, :timeout}
  end

  defp condition_result({:ok, %{"passed" => passed}}) when is_boolean(passed), do: {:ok, passed}
  defp condition_result({:ok, _}), do: {:error, :invalid_condition_output}
  defp condition_result({:error, :timeout}), do: {:error, :timeout}
  defp condition_result({:error, _}), do: {:error, :condition_workflow_failed}

  defp condition_result({:suspended, run}) do
    Workflows.cancel_run(run)
    {:error, :condition_workflow_suspended}
  end

  defp collect(%Workflow{id: id} = workflow, lookup, authorized?, definitions, path, budget) do
    with :ok <- validate_definition(workflow, authorized?.(id), path),
         %{graph: graph} = definition <-
           Map.get_lazy(definitions, id, fn ->
             %{graph: Workflows.serialize_steps(workflow), locked?: workflow.locked}
           end),
         {:ok, budget} <- consume_budget(graph["nodes"], graph["edges"], budget) do
      definitions = Map.put(definitions, id, definition)

      collect_nodes(
        graph["nodes"],
        {:ok, definitions, budget},
        lookup,
        authorized?,
        MapSet.put(path, id)
      )
    end
  end

  defp collect_nodes(nodes, initial, lookup, authorized?, path) do
    Enum.reduce_while(nodes, initial, fn
      %{"type" => "workflow", "params" => %{"workflow_ref" => ref}}, {:ok, definitions, budget} ->
        case collect_reference(ref, lookup, authorized?, definitions, path, budget) do
          {:ok, _, _} = result -> {:cont, result}
          {:error, _} = error -> {:halt, error}
        end

      %{"type" => "workflow"}, _acc ->
        {:halt, {:error, :condition_workflow_not_found}}

      _node, acc ->
        {:cont, acc}
    end)
  end

  defp collect_reference(ref, lookup, authorized?, definitions, path, budget) do
    with {:ok, id} <- Ecto.UUID.cast(ref),
         %Workflow{id: ^id, managed_by: nil} = workflow <- lookup.(id) do
      collect(workflow, lookup, authorized?, definitions, path, budget)
    else
      _ -> {:error, :condition_workflow_not_found}
    end
  end

  defp fetch_snapshot(definitions, ref) do
    with {:ok, id} <- Ecto.UUID.cast(ref),
         {:ok, %{graph: graph}} <- Map.fetch(definitions, id) do
      {:ok, graph}
    else
      _ -> {:error, :condition_workflow_not_found}
    end
  end

  defp validate_definition(workflow, permitted, path) do
    cond do
      permitted != true -> {:error, :condition_workflow_unauthorized}
      MapSet.member?(path, workflow.id) -> {:error, :condition_workflow_cycle}
      workflow.status != "active" -> {:error, :condition_workflow_inactive}
      true -> :ok
    end
  end

  defp consume_budget(nodes, edges, budget) do
    remaining = budget - length(nodes) - length(edges)
    if remaining >= 0, do: {:ok, remaining}, else: {:error, :condition_workflow_too_large}
  end

  defp validate_graph(%{"nodes" => nodes, "edges" => edges}) do
    with :ok <- validate_edges(edges),
         :ok <- validate_each(nodes, &validate_step/1) do
      parents = MapSet.new(edges, & &1["from"])
      {upstream, leaves} = Enum.split_with(nodes, &MapSet.member?(parents, &1["name"]))

      case leaves do
        [%{"params" => %{"on_fail" => mode}}] when mode in ["continue", :continue] ->
          validate_each(upstream, &validate_nonhalting_step/1)

        _ ->
          {:error, {:condition_terminal_output, Enum.map(leaves, & &1["name"])}}
      end
    end
  end

  # Pruning the only path to the decision produces an incomplete run, not false.
  defp validate_edges(edges) do
    cond do
      Enum.any?(edges, &Map.has_key?(&1, "condition")) ->
        {:error, :condition_workflow_conditional_edge}

      Enum.any?(edges, &Map.has_key?(&1, "mapping")) ->
        {:error, :condition_workflow_mapping_unsupported}

      true ->
        :ok
    end
  end

  defp validate_nonhalting_step(%{"params" => %{"on_fail" => mode}})
       when mode in ["continue", :continue],
       do: :ok

  defp validate_nonhalting_step(%{"name" => name}),
    do: {:error, {:condition_workflow_halting_step, name}}

  defp validate_step(%{"type" => "action", "module" => module, "params" => params} = node)
       when module in @condition_modules do
    with :ok <- validate_input(params),
         :ok <- Condition.validate(node) do
      validate_each(Map.get(params, "conditions", []), &validate_comparison/1)
    end
  end

  defp validate_step(%{"name" => name}), do: {:error, {:condition_step_not_allowed, name}}

  defp validate_input(params) do
    permitted = ~w(conditions input match on_fail)

    if Map.get(params, "input") in [nil, "start"] and
         Enum.all?(Map.keys(params), &(&1 in permitted)) do
      :ok
    else
      {:error, :condition_workflow_input_unsupported}
    end
  end

  defp validate_comparison(%{"conditions" => conditions}),
    do: validate_each(conditions, &validate_comparison/1)

  defp validate_comparison(%{"key" => key} = comparison) when is_binary(key) do
    field = String.replace_prefix(key, "start.", "")

    case Map.fetch(Incoming.routing_fact_types(), field) do
      :error ->
        {:error, {:unknown_routing_fact, key}}

      {:ok, type} ->
        if valid_comparison?(type, comparison),
          do: :ok,
          else: {:error, {:invalid_routing_operand, key}}
    end
  end

  defp validate_comparison(_), do: {:error, :condition_workflow_input_unsupported}

  defp valid_comparison?(type, comparison) do
    op = Map.get(comparison, "op") || "eq"
    operand = Map.get(comparison, "value")
    default = Map.get(comparison, "default")

    {_, kind} = List.keyfind(operator_kinds(type), op, 0, {op, nil})

    is_nil(Map.get(comparison, "type")) and
      (is_nil(default) or fact_value?(type, default)) and valid_operand?(type, kind, operand)
  end

  defp valid_operand?(_type, :presence, _operand), do: true
  defp valid_operand?(_type, :string, operand), do: is_binary(operand)

  defp valid_operand?(type, :facts, operand) when is_list(operand),
    do: Enum.all?(operand, &fact_value?(type, &1))

  defp valid_operand?(type, :fact, operand), do: fact_value?(type, operand)
  defp valid_operand?(_type, _kind, _operand), do: false

  defp fact_value?(:boolean, value), do: is_boolean(value)
  defp fact_value?({:enum, values}, value), do: value in values
  defp fact_value?(:string_list, value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  defp validate_each(items, validate) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case validate.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
