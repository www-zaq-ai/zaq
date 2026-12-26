defmodule Zaq.Engine.RoutingConditionWorkflow do
  @moduledoc """
  Validates and evaluates saved workflows used as incoming routing conditions.

  Callers supply authorization and definition lookup. The resulting dependency
  IDs are needed for locking; validation itself does not change or run workflows.
  """

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Workflow.Condition
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.{Composition, Workflow}
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor

  @condition_modules [inspect(Condition), Atom.to_string(Condition)]
  @max_graph_size 64

  @doc "Saves one routing-owned Condition for a rule being written by trusted Engine code."
  @spec create_managed(String.t(), map()) :: {:ok, Workflow.t()} | {:error, term()}
  def create_managed(name, params) when is_binary(name) and is_map(params) do
    with {:ok, node} <- managed_node(params) do
      Workflows.create_managed_workflow(
        %{"name" => name, "status" => "active", "nodes" => [node], "edges" => []},
        :incoming_routing
      )
    end
  end

  @doc "Evaluates an unsaved builder condition without creating a workflow or Action run record."
  def preview_builder(params, facts, deadline) do
    with {:ok, remaining} <- remaining_budget(deadline),
         {:ok, node} <- managed_node(params),
         facts = routing_input(facts),
         {:ok, input} <-
           ActionContract.normalize(Condition, Map.put(node["params"], "input", facts)) do
      context = %{__cascade__: %{"start" => facts}}

      Condition
      |> Jido.Exec.run(input, context,
        timeout: remaining,
        max_retries: 0,
        log_level: :emergency,
        telemetry: :silent
      )
      |> preview_result(deadline)
    end
  end

  defp preview_result(result, deadline) do
    with {:ok, _} <- remaining_budget(deadline) do
      case result do
        {:ok, %{passed: passed}} when is_boolean(passed) -> {:ok, passed}
        _ -> {:error, :condition_workflow_failed}
      end
    end
  end

  defp managed_node(params) do
    node = %{
      "name" => "eligible",
      "index" => 0,
      "type" => "action",
      "module" => inspect(Condition),
      "params" => Map.put(params, "on_fail", "continue")
    }

    with :ok <- validate_step(node), do: {:ok, node}
  end

  @doc "Validates the workflow and all referenced definitions against the routing contract."
  @spec validate(Workflow.t(), (String.t() -> Workflow.t() | nil), (String.t() -> boolean())) ::
          {:ok,
           %{
             workflow_id: String.t(),
             workflow_ids: [String.t()],
             snapshot: Composition.snapshot()
           }}
          | {:error, term()}
  def validate(%Workflow{} = workflow, lookup, authorized?) do
    with {:ok, definitions, _remaining} <-
           collect(workflow, lookup, authorized?, %{}, MapSet.new(), @max_graph_size),
         {:ok, graph} <-
           Composition.expand(definitions[workflow.id], &fetch_snapshot(definitions, &1)),
         :ok <- Composition.validate(graph, fn _ -> {:error, :condition_workflow_not_found} end),
         :ok <- validate_graph(graph) do
      {:ok,
       %{
         workflow_id: workflow.id,
         workflow_ids: definitions |> Map.keys() |> Enum.sort(),
         snapshot: graph
       }}
    end
  end

  @doc "Evaluates the validated graph using the remainder of an absolute monotonic routing deadline."
  @spec evaluate(Workflow.t(), map(), map(), map() | nil, integer()) ::
          {:ok, boolean()} | {:error, atom()}
  def evaluate(
        %Workflow{id: id} = workflow,
        %{workflow_id: id, snapshot: snapshot},
        facts,
        actor,
        deadline
      )
      when is_map(facts) and is_integer(deadline) do
    with {:ok, _remaining} <- remaining_budget(deadline),
         {:ok, actor} <- validate_actor(actor) do
      source = Event.new(%{}, :engine, actor: actor, assigns: %{"input" => routing_input(facts)})

      case Workflows.create_run(workflow, source, %{}, mode: :ephemeral, audit_destination: :none) do
        {:ok, run} -> start_validated_run(run, snapshot, deadline)
        {:error, _} -> {:error, :condition_workflow_unavailable}
      end
    end
  end

  def evaluate(_workflow, _validation, _facts, _actor, _deadline),
    do: {:error, :condition_workflow_changed}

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
      run
      |> Workflows.start_run(return: :output, timeout_ms: remaining)
      |> condition_result()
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
         graph <- Map.get_lazy(definitions, id, fn -> Workflows.serialize_steps(workflow) end),
         {:ok, budget} <- consume_budget(graph, budget) do
      definitions = Map.put(definitions, id, graph)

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
         {:ok, graph} <- Map.fetch(definitions, id) do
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

  defp consume_budget(%{"nodes" => nodes, "edges" => edges}, budget) do
    remaining = budget - length(nodes) - length(edges)
    if remaining >= 0, do: {:ok, remaining}, else: {:error, :condition_workflow_too_large}
  end

  defp validate_graph(%{"nodes" => nodes, "edges" => edges}) do
    with :ok <- validate_mappings(edges),
         :ok <- validate_each(nodes, &validate_step/1) do
      parents = MapSet.new(edges, & &1["from"])
      leaves = Enum.reject(nodes, &MapSet.member?(parents, &1["name"]))

      case leaves do
        [%{"params" => %{"on_fail" => mode}}] when mode in ["continue", :continue] -> :ok
        _ -> {:error, {:condition_terminal_output, Enum.map(leaves, & &1["name"])}}
      end
    end
  end

  defp validate_mappings(edges) do
    if Enum.any?(edges, &Map.has_key?(&1, "mapping")),
      do: {:error, :condition_workflow_mapping_unsupported},
      else: :ok
  end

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

    is_nil(Map.get(comparison, "type")) and
      (is_nil(default) or fact_value?(type, default)) and valid_operand?(type, op, operand)
  end

  defp valid_operand?(_type, op, _operand) when op in ~w(empty not_empty), do: true
  defp valid_operand?(:string_list, "contains", operand), do: is_binary(operand)

  defp valid_operand?(type, "in", operand) when is_list(operand) and type != :string_list,
    do: Enum.all?(operand, &fact_value?(type, &1))

  defp valid_operand?(type, op, operand) when op in ~w(eq neq), do: fact_value?(type, operand)
  defp valid_operand?(_type, _op, _operand), do: false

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
