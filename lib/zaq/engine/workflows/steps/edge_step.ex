defmodule Zaq.Engine.Workflows.Steps.EdgeStep do
  @moduledoc """
  Infrastructure Jido.Action injected by `DagBuilder` on edges that carry a
  `condition` and/or a `mapping`.

  ## Contract (D-1)

  - **Input**: the upstream node's output fact (atom-keyed map), merged with the
    edge's static metadata keys (`__edge_condition__`, `__edge_mapping__`,
    `__edge_name__`) by Runic's ActionNode execution.
  - **Condition present and false**: raises `ConditionNotMet` — Runic marks this
    step `:failed` and prunes the downstream subgraph via `skip_downstream_subgraph`.
    The downstream action node's `StepRunner` never runs → no failed `StepRun`
    row → `finalize/2` sees the run as `"completed"` (or `"incomplete"` when no
    leaf is ever reached).
  - **Mapping**: source keys listed as mapping values are consumed (removed from the
    output); all other keys are passed through unchanged; target keys are added.
    The engine's `__cascade__` is retained when mapped into an Action input so
    StepRunner can preserve prior outputs and append the next node's result.
    A mapped value that is (or contains) a struct passes through unnormalized —
    only plain map/list values have their keys atomized.
  - **Output**: `{:ok, transformed_fact}` — the downstream node's `StepRunner`
    receives this as its input fact.

  ## Failure semantics (edge condition/mapping crash vs. condition-not-met)

  A `completed` `StepRun` row is written **only after the mapping succeeds** —
  never before. Three outcomes:

  | Outcome                          | StepRun row               | Run status effect                    |
  |-----------------------------------|----------------------------|---------------------------------------|
  | condition true (or absent) + mapping ok | `completed`         | run may finalize `completed`          |
  | condition false (`ConditionNotMet`)     | `skipped`            | downstream pruned; run may finalize `incomplete` if no leaf is reached |
  | unexpected raise (bad op, mapping crash, etc.) | `failed`      | downstream pruned; run finalizes `failed` with the edge in `failed_steps` |

  An unexpected raise (anything other than `ConditionNotMet`) is caught, an
  idempotent `failed` `StepRun` row is written (same idempotency guard as the
  `completed`/`skipped` writers — safe under Jido retry), and the exception is
  reraised unchanged. Runic still prunes the downstream subgraph either way; the
  row is what lets `finalize/2` tell an infrastructure crash apart from a
  legitimate pruned branch.

  This module is NOT wrapped by `StepRunner` (see D-3). It is infrastructure;
  it never appears in `StepRun` rows except via the `failed`/`skipped`/`completed`
  guard rows written above.
  """

  use Jido.Action, name: "zaq_edge_step", schema: []

  alias Zaq.Engine.Workflows.Conditions.ConditionNotMet
  alias Zaq.Engine.Workflows.EdgeCondition
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.FactLookup

  @edge_keys [
    :__edge_condition__,
    :__edge_mapping__,
    :__edge_name__,
    :__edge_source_index__,
    :run_id
  ]

  @impl true
  def run(params, context) do
    condition = Map.get(params, :__edge_condition__)
    mapping = Map.get(params, :__edge_mapping__) || %{}
    edge_name = Map.get(params, :__edge_name__, "edge")
    run_id = Map.get(params, :run_id)
    store = trace_store(run_id, context)
    source_index = Map.get(params, :__edge_source_index__, 0)

    fact = Map.drop(params, @edge_keys)

    try do
      maybe_check_condition(condition, fact, edge_name, store, source_index, context[:config])
      # Compute the mapped output BEFORE writing the "completed" row — a crash
      # here must never leave a `completed` StepRun row for an edge that
      # produced no fact (see the `rescue` clause below).
      output = apply_mapping(fact, mapping)
      write_trace(store, edge_name, source_index, {:completed, %{}, []})

      {:ok, output}
    rescue
      e in ConditionNotMet ->
        # The condition check already recorded the skip.
        reraise e, __STACKTRACE__

      e ->
        # Any other raise is infrastructure-level and otherwise invisible: Runic
        # prunes the downstream subgraph silently (same as ConditionNotMet) with
        # no failed row and no log. Write a failed StepRun row so `finalize/2`
        # marks the run `"failed"` (with this edge in `failed_steps`) instead of
        # a silent `"incomplete"`, then reraise — Runic still prunes downstream.
        outcome = {:failed, %{reason: Exception.message(e)}, [], []}
        write_trace(store, edge_name, source_index, outcome)

        reraise e, __STACKTRACE__
    end
  end

  defp maybe_check_condition(nil, _fact, _name, _store, _source_index, _config), do: :ok

  defp maybe_check_condition(condition, fact, edge_name, store, source_index, config) do
    field = condition["field"] || condition[:field]
    op = to_op(condition["op"] || condition[:op])
    expected = Map.get(condition, "value", Map.get(condition, :value))
    type = condition["type"] || condition[:type]
    actual = lookup(fact, field)

    unless EdgeCondition.evaluate(op, actual, expected, type: type, config: config) do
      evidence = %{
        field: field,
        op: to_string(op),
        actual: inspect(actual),
        expected: inspect(expected)
      }

      write_trace(store, edge_name, source_index, {:skipped, evidence})

      raise ConditionNotMet,
        condition_name: edge_name,
        field: field,
        op: op,
        actual: actual,
        expected: expected
    end
  end

  defp trace_store(nil, _context), do: nil
  defp trace_store(run_id, context), do: Execution.from_context(context, run_id).store

  defp write_trace(nil, _edge_name, _source_index, _outcome), do: :ok

  # A guard evaluated again on replay keeps the original step record.
  defp write_trace(store, edge_name, source_index, outcome) do
    unless ExecutionStore.find_step(store, edge_name) do
      {:ok, step_run} =
        ExecutionStore.start_step(store, %{
          step_name: edge_name,
          step_index: source_index,
          status: "running"
        })

      ExecutionStore.finish_step(store, step_run, outcome)
    end
  end

  @doc "Applies the shared edge mapping contract to a fact, including cascade references."
  @spec apply_mapping(map(), map()) :: map()
  def apply_mapping(fact, mapping) when map_size(mapping) == 0, do: fact

  def apply_mapping(fact, mapping) do
    source_atom_keys =
      mapping
      |> MapSet.new(fn {_t, s} -> to_key(s) end)
      |> MapSet.delete(:__cascade__)

    base = Map.drop(fact, MapSet.to_list(source_atom_keys))

    remapped =
      Map.new(mapping, fn {target, source} ->
        {to_key(target), lookup(fact, source) |> normalize_value()}
      end)

    Map.merge(base, remapped)
  end

  # Normalize keys of values extracted from the JSONB cascade so downstream
  # actions can use atom-key access regardless of whether the run resumed from DB.
  # Only data that flows through an edge mapping is normalized — unmodified cascade
  # facts (e.g. raw email maps) are left untouched.
  defp normalize_value(list) when is_list(list), do: Enum.map(list, &normalize_value/1)

  # A struct's keys are already atoms — there is nothing to normalize, and
  # `Map.new/2` (the map clause below) crashes on structs with
  # `Protocol.UndefinedError` because they are not `Enumerable`. Structs pass
  # through untouched; JSONB persistence still flattens them on the way out
  # via `StepRunner.json_safe/1`, unchanged.
  defp normalize_value(%_{} = struct), do: struct

  defp normalize_value(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {try_to_atom(k), normalize_value(v)}
      {k, v} -> {k, normalize_value(v)}
    end)
  end

  defp normalize_value(other), do: other

  defp try_to_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> key
  end

  # Resolve a field/source reference against the fact via the shared cascade-aware
  # resolver. Edge routing treats an absent reference as `nil` (a false condition,
  # or a nil-mapped value), so the `{:ok, _} | :error` contract is collapsed here.
  # See `FactLookup` for the supported `"field"` / `"step.field"` / `"step.map.field"`
  # forms.
  defp lookup(fact, key) do
    case FactLookup.fetch(fact, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # Convert a string key to an existing atom, falling back to the original
  # string if the atom has never been interned (avoids atom exhaustion).
  defp to_key(s) when is_binary(s) do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> s
  end

  defp to_key(k), do: k

  # Convert a string or atom op to an atom understood by EdgeCondition.
  defp to_op(op) when is_atom(op), do: op

  defp to_op(op) when is_binary(op) do
    String.to_existing_atom(op)
  rescue
    ArgumentError -> op
  end
end
