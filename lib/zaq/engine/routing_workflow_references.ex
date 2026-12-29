defmodule Zaq.Engine.RoutingWorkflowReferences do
  @moduledoc """
  Tracks routing's direct, composed, and implicit workflow dependencies.

  Rule writes must use the same transaction as reference changes. Migrations own
  the implicit chat policy, which runtime lookups address as `:default`.
  Routing is the sole consumer of the workflow boolean lock for these
  definitions. A pre-existing lock with no routing reference is never adopted.
  """

  use Ecto.Schema
  import Ecto.Query

  alias Zaq.Engine.{IncomingMessageRoutingRule, RoutingConditionWorkflow, Workflows}
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Repo

  @primary_key false
  schema "routing_workflow_references" do
    field :rule_id, :id
    field :workflow_id, :binary_id
  end

  @type source :: pos_integer() | :default

  @doc "Loads the locked definitions belonging to this routing reference."
  @spec locked_workflows(source()) :: %{String.t() => Workflow.t()}
  def locked_workflows(source) do
    source
    |> reference_query()
    |> join(:inner, [ref], workflow in Workflow, on: ref.workflow_id == workflow.id)
    |> where([_ref, workflow], workflow.locked == true)
    |> select([_ref, workflow], workflow)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  @doc "Reads candidates and their locked workflow definitions in one database statement."
  def candidate_snapshot(candidates, include_default?) do
    candidate_ids = select(candidates, [rule], rule.id)

    references =
      from(ref in __MODULE__,
        where:
          ref.rule_id in subquery(candidate_ids) or (^include_default? and is_nil(ref.rule_id))
      )

    from(rule in subquery(candidates),
      full_join: ref in subquery(references),
      on: ref.rule_id == rule.id,
      left_join: workflow in Workflow,
      on: workflow.id == ref.workflow_id and workflow.locked == true,
      select: {rule, ref.rule_id, workflow}
    )
    |> Repo.all()
    |> Enum.reduce({%{}, %{}}, &collect_candidate/2)
    |> then(fn {rules, definitions} -> {Map.values(rules), definitions} end)
  end

  defp collect_candidate({rule, rule_id, workflow}, {rules, definitions}) do
    rules =
      case rule do
        %{id: id} when not is_nil(id) -> Map.put(rules, id, rule)
        _ -> rules
      end

    definitions =
      case workflow do
        %Workflow{id: id} when not is_nil(id) ->
          Map.update(
            definitions,
            rule_id || :default,
            %{id => workflow},
            &Map.put(&1, id, workflow)
          )

        _ ->
          definitions
      end

    {rules, definitions}
  end

  @doc "Returns the IDs routing already owns among the supplied workflow definitions."
  def owned_workflow_ids([]), do: MapSet.new()

  def owned_workflow_ids(ids) do
    from(ref in __MODULE__,
      where: ref.workflow_id in ^ids,
      distinct: true,
      select: ref.workflow_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "Checks whether an unmanaged definition can be attached without changing any locks."
  def validate_link(workflow, lookup, authorized?, owned_ids \\ &owned_workflow_ids/1)

  def validate_link(workflow, lookup, authorized?, owned_ids) do
    validate_link_candidate(workflow, lookup, authorized?, true, owned_ids)
  end

  @doc "Validates an external workflow selection before an unsaved rule can use it."
  def prepare_link(id, authorized?) do
    with {:ok, id} <- cast_workflow_id(id),
         %Workflow{} = workflow <- Repo.get(Workflow, id),
         {:ok, validated} <- validate_link(workflow, &Repo.get(Workflow, &1), authorized?) do
      {:ok, workflow, validated}
    else
      nil -> {:error, :condition_workflow_not_found}
      {:error, _} = error -> error
    end
  end

  @doc "Rechecks a prepared external link's availability without rebuilding its graph."
  def current_preview_link(workflow, validated, authorized?) do
    definitions =
      from(w in Workflow,
        where: w.id in ^validated.workflow_ids and w.status == "active" and is_nil(w.managed_by)
      )
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    locked_ids = for {id, %{locked: true}} <- definitions, do: id

    with true <- map_size(definitions) == length(validated.workflow_ids),
         true <- Enum.all?(validated.workflow_ids, &(authorized?.(&1) == true)),
         %Workflow{} = current <- Map.get(definitions, workflow.id),
         true <- Workflows.serialize_steps(current) == Workflows.serialize_steps(workflow),
         :ok <- check_lock_ownership(locked_ids, &owned_workflow_ids/1) do
      {:ok, current}
    else
      _ -> {:error, :condition_workflow_unavailable}
    end
  end

  @doc "Checks an existing rule's workflow without creating or changing references."
  def validate_kept_link(workflow, authorized?) do
    validate_link_candidate(
      workflow,
      &Repo.get(Workflow, &1),
      authorized?,
      false,
      &owned_workflow_ids/1
    )
  end

  defp validate_link_candidate(workflow, lookup, authorized?, new_link?, owned_ids) do
    with {:ok, validated} <- validate_candidate(workflow, lookup, authorized?, new_link?),
         :ok <- check_lock_ownership(validated.locked_workflow_ids, owned_ids) do
      {:ok, validated}
    end
  end

  @doc "Serializes routing rule and workflow dependency mutations in a database transaction."
  @spec transact((-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def transact(operation) do
    Repo.transact(fn ->
      lock_mutations()
      operation.()
    end)
  end

  @doc "Locks routing mutations within an existing transaction before locking owner rows."
  def lock_mutations do
    true = Repo.in_transaction?()

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "routing_workflow_references"
    ])

    :ok
  end

  @doc "Validates and records the graph used by a saved rule."
  @spec attach(pos_integer(), String.t(), (String.t() -> boolean()), keyword()) ::
          {:ok, map()} | {:error, term()}
  def attach(rule_id, workflow_id, authorized?, opts \\ []) when is_integer(rule_id) do
    new_link? = opts[:new_link] == true

    transact(fn ->
      previous = ids(rule_id)

      with {:ok, workflow_id} <- cast_workflow_id(workflow_id),
           :ok <- ensure_rule_target(rule_id, workflow_id),
           {:ok, initial} <-
             validate_candidate(
               Repo.get(Workflow, workflow_id),
               &Repo.get(Workflow, &1),
               authorized?,
               new_link?
             ),
           workflows <- lock_definitions(previous ++ initial.workflow_ids),
           {:ok, verified} <-
             validate_candidate(
               Map.get(workflows, workflow_id),
               &Map.get(workflows, &1),
               authorized?,
               new_link?
             ),
           :ok <- same_graph(initial, verified),
           :ok <- check_lock_ownership(verified.locked_workflow_ids, &owned_workflow_ids/1),
           :ok <- lock_references(verified.workflow_ids, workflows),
           :ok <- replace_refs(rule_id, verified.workflow_ids),
           :ok <- release_refs(previous -- verified.workflow_ids, workflows) do
        {:ok, verified}
      end
    end)
  end

  @doc "Removes or clears a rule and releases dependencies that were only used by that rule."
  @spec detach(pos_integer(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def detach(rule_id, update_rule) when is_integer(rule_id) do
    transact(fn ->
      previous = ids(rule_id)
      workflows = lock_definitions(previous)

      with :ok <- replace_refs(rule_id, []),
           {:ok, result} <- update_rule.(),
           :ok <- ensure_cleared(rule_id),
           :ok <- release_refs(previous, workflows) do
        {:ok, result}
      end
    end)
  end

  defp ensure_rule_target(rule_id, workflow_id) do
    case Repo.get(IncomingMessageRoutingRule, rule_id) do
      %IncomingMessageRoutingRule{condition_workflow_id: ^workflow_id} -> :ok
      _ -> {:error, :condition_rule_changed}
    end
  end

  defp ensure_cleared(rule_id) do
    case Repo.get(IncomingMessageRoutingRule, rule_id) do
      nil -> :ok
      %IncomingMessageRoutingRule{condition_workflow_id: nil} -> :ok
      _ -> {:error, :condition_rule_changed}
    end
  end

  defp cast_workflow_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :condition_workflow_not_found}
    end
  end

  defp validate_candidate(%Workflow{managed_by: owner}, _lookup, _authorized?, true)
       when not is_nil(owner),
       do: {:error, :condition_workflow_not_found}

  defp validate_candidate(%Workflow{} = workflow, lookup, authorized?, _new_link?),
    do: RoutingConditionWorkflow.validate(workflow, lookup, authorized?)

  defp validate_candidate(nil, _lookup, _authorized?, _new_link?),
    do: {:error, :condition_workflow_not_found}

  defp same_graph(%{snapshot: graph, workflow_ids: ids}, %{snapshot: graph, workflow_ids: ids}),
    do: :ok

  defp same_graph(_, _), do: {:error, :condition_workflow_changed}

  defp check_lock_ownership([], _owned_ids), do: :ok

  defp check_lock_ownership(locked_ids, owned_ids) do
    if MapSet.subset?(MapSet.new(locked_ids), owned_ids.(locked_ids)),
      do: :ok,
      else: {:error, :condition_workflow_lock_unowned}
  end

  defp lock_definitions(ids) do
    from(workflow in Workflow,
      where: workflow.id in ^ids,
      order_by: workflow.id,
      lock: "FOR UPDATE"
    )
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  defp lock_references(ids, workflows) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case lock_reference(Map.fetch!(workflows, id)) do
        {:ok, _workflow} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp lock_reference(%Workflow{locked: true} = workflow), do: {:ok, workflow}
  defp lock_reference(workflow), do: Workflows.lock_workflow(workflow)

  defp release_refs(ids, workflows) do
    Enum.reduce_while(ids, :ok, fn id, :ok ->
      case release_reference(Map.fetch!(workflows, id)) do
        {:ok, _workflow} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp release_reference(%Workflow{id: id} = workflow) do
    if referenced?(id) do
      {:ok, workflow}
    else
      with {:ok, unlocked} <- Workflows.unlock_workflow(workflow) do
        dispose_unreferenced(unlocked)
      end
    end
  end

  defp dispose_unreferenced(%Workflow{managed_by: :incoming_routing} = workflow),
    do: Workflows.delete_workflow(workflow)

  defp dispose_unreferenced(workflow), do: {:ok, workflow}

  defp referenced?(id), do: Repo.exists?(from ref in __MODULE__, where: ref.workflow_id == ^id)

  defp ids(source) do
    source |> reference_query() |> select([ref], ref.workflow_id) |> Repo.all()
  end

  defp replace_refs(rule_id, workflow_ids) do
    Repo.delete_all(reference_query(rule_id))
    Repo.insert_all(__MODULE__, Enum.map(workflow_ids, &%{rule_id: rule_id, workflow_id: &1}))
    :ok
  end

  defp reference_query(:default), do: from(ref in __MODULE__, where: is_nil(ref.rule_id))
  defp reference_query(id), do: from(ref in __MODULE__, where: ref.rule_id == ^id)
end
