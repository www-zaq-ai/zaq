defmodule Zaq.Agent.Tools.Workflow.Condition do
  @moduledoc """
  Matches field comparisons against an input map, with nested all/any groups.
  An empty outer group matches in `all` mode and fails in `any` mode.

  The behaviour on success and failure depends on `on_fail`:

  - `:halt` (default) — the **linear-guard** mode. The condition matches →
    `{:ok, %{passed: true, input: input}}` (the input is passed through so the next
    step in the chain can read it). Otherwise → `{:error, reason}` where
    `reason` is a human-readable sentence naming each failed field, its expected
    value, and the actual value — e.g.
    `Condition not met: position must equal "CFO" but was "CTO"` — which stops the
    workflow step and is shown verbatim in the run view.
  - `:continue` — the **routing** mode (if/else branching). Returns
    `{:ok, %{passed: true}}` or `{:ok, %{passed: false, failed_conditions: [...]}}` so
    downstream **edges** route on the `passed` flag (node evaluates, edge routes).
    `input` is deliberately **omitted** here: passing a generic `input` through would
    clobber a downstream node's own `input` param (the fact wins on a key collision —
    e.g. `RunAgent`'s prompt template). The evaluated data is still reachable via
    cascade (`<node>.input.*`) and the persistent `start.*` namespace.

  `on_fail` may be given as an atom (`:halt` / `:continue`) or, when authored in a
  persisted workflow, as the equivalent string (`"halt"` / `"continue"`).

  A dotted `input` reference must resolve to a map or string. Unresolved
  references are treated as literal strings.

  ## Condition format

  Each condition is a map with a `"key"` and `"value"` entry, plus an optional
  `"op"` (defaults to `"eq"`) and optional `"type"`. The outer `match` defaults
  to `"all"`. To nest a group, include `"match"` (`"all"` or `"any"`) and a
  non-empty `"conditions"` list in place of a comparison:

      %{"match" => "any", "conditions" => [
        %{"key" => "active", "value" => true},
        %{"key" => "flagged", "value" => false}
      ]}

  Missing facts do not match without a non-nil `"default"`. An explicitly nil
  fact can satisfy `"empty"` or equality to nil, but cannot establish `"neq"`.

  ## Date conditions

  Set `"type" => "date"` or `"type" => "datetime"` to compare `%Date{}` /
  `%DateTime{}` values chronologically (via `Zaq.Engine.Workflows.EdgeCondition`
  / `DateOperand`) instead of by term order. The `"value"` accepts an ISO8601
  string, a sentinel (`"today"` / `"now"`), or a relative map — so "last email
  older than 7 days" is:

      %{"key" => "last_sent_at", "type" => "datetime", "op" => "lt",
        "value" => %{"from" => "now", "days" => -7}}

  Keys are resolved through `Zaq.Engine.Workflows.FactLookup` — the same cascade-aware
  resolver edges use — so besides plain top-level keys a `"key"` may reference a
  node-qualified result (`"store_context.record.id"`) or the persistent trigger
  namespace (`"start.company website"`). Both atom and string key forms resolve, so
  the tool works against in-memory and JSONB-rehydrated facts transparently.

  ## Example

      input:      %{active: true, flagged: false, name: "John"}
      conditions: [%{"key" => "active", "value" => true},
                   %{"key" => "flagged", "value" => false}]
      → %{passed: true, input: %{active: true, flagged: false, name: "John"}}
  """

  @input_types [Zoi.map(), Zoi.string()]
  @resolved_input_schema Zoi.union(@input_types)

  @behaviour Zaq.Engine.Workflows.Node

  use Zaq.Engine.Workflows.Action,
    name: "condition",
    description: "Matches field comparisons against an input map using all/any groups.",
    schema:
      Zoi.object(%{
        input:
          Zoi.union(@input_types,
            description:
              "Map to evaluate, normally supplied by an upstream node or Batch/Iterate. " <>
                "A dotted string such as \"build_history.metadata\" resolves against the run " <>
                "cascade. If omitted on a workflow step, Condition uses the incoming root fact. " <>
                "Use \"start.<field>\" to refer to the trigger payload."
          ),
        conditions:
          Zoi.list(Zoi.map(),
            description:
              ~s|Comparisons with "key" and "value", or nested groups with "match" and a non-empty "conditions" array. The optional "op" defaults to "eq". Supported ops: eq, neq, gt, lt, gte, lte, not_empty, empty, in, contains. Use contains for a scalar member of a list-valued fact. For "type" of "date" or "datetime", "value" may be an ISO8601 string, "today", "now", or a relative map such as %{"from" => "now", "days" => -7}. Defaults to an empty list.|
          )
          |> Zoi.optional(),
        match:
          Zoi.enum([:all, :any],
            description: "Require all comparisons or any comparison. Defaults to all."
          )
          |> Zoi.optional(),
        on_fail:
          Zoi.enum([:halt, :continue],
            description:
              "Defaults to halt, which stops the workflow on a failed condition. " <>
                "Use continue to return a routing result with passed: false."
          )
          |> Zoi.optional()
      }),
    output_schema:
      Zoi.object(%{
        passed: Zoi.boolean(description: "True if the condition matched."),
        input:
          Zoi.union(@input_types,
            description:
              "Resolved input, passed through in halt mode. Continue mode omits it so " <>
                "it cannot overwrite a downstream node's input."
          )
          |> Zoi.optional(),
        failed_conditions:
          Zoi.list(Zoi.map(),
            description: "Rules that did not match. Present only when passed is false."
          )
          |> Zoi.optional()
      })

  alias Zaq.Engine.Workflows.EdgeCondition
  alias Zaq.Engine.Workflows.FactLookup

  require Logger

  @impl Jido.Action
  def on_before_validate_params(params) do
    {:ok, Map.put_new_lazy(params, :input, fn -> root_input(params) end)}
  end

  @impl Jido.Action
  def run(params, context) do
    case Zoi.parse(@resolved_input_schema, resolve_input(params, context)) do
      {:ok, input} ->
        with {:ok, match, conditions} <- validate_definition(params) do
          evaluate(input, params, context, match, conditions)
        end

      {:error, _} ->
        {:error, "Condition input must resolve to a map or string"}
    end
  end

  @impl Zaq.Engine.Workflows.Node
  def validate(%{"params" => params}) do
    case validate_definition(params) do
      {:ok, _, _} -> :ok
      {:error, _} = error -> error
    end
  end

  # Zoi defaults would mark the fields as required inputs for Batch.
  defp validate_definition(params) do
    match = normalize_match(field(params, :match, :all))
    conditions = field(params, :conditions, [])

    with :ok <- validate_group(match, conditions, "conditions", true) do
      {:ok, match, conditions}
    end
  end

  defp validate_group(nil, _conditions, path, _allow_empty?),
    do: invalid_definition(path, ~s(match must be "all" or "any"))

  defp validate_group(_match, conditions, path, _allow_empty?) when not is_list(conditions),
    do: invalid_definition(path, "expected a list of rules")

  defp validate_group(_match, [], path, false),
    do: invalid_definition(path, "a group requires at least one rule")

  defp validate_group(_match, conditions, path, _allow_empty?) do
    conditions
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {condition, index}, :ok ->
      case validate_rule(condition, "#{path}[#{index}]") do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_rule(rule, path) when is_map(rule) and not is_struct(rule) do
    if group?(rule) do
      if only_fields?(rule, [:match, :conditions]) do
        validate_group(
          normalize_match(field(rule, :match)),
          field(rule, :conditions),
          path <> ".conditions",
          false
        )
      else
        invalid_definition(path, "a group may only contain match and conditions")
      end
    else
      validate_comparison(rule, path)
    end
  end

  defp validate_rule(_rule, path), do: invalid_definition(path, "expected a rule object")

  defp validate_comparison(rule, path) do
    key = field(rule, :key)
    op = field(rule, :op) || :eq
    type = field(rule, :type)

    cond do
      not only_fields?(rule, [:key, :op, :type, :value, :default]) ->
        invalid_definition(path, "unexpected comparison fields")

      not field_key?(key) ->
        invalid_definition(path, "expected a field key")

      type not in [nil, "date", "datetime", :date, :datetime] ->
        invalid_definition(path, "unsupported comparison type")

      not has_field?(rule, :value) and op not in [:empty, :not_empty, "empty", "not_empty"] ->
        invalid_definition(path, "expected a comparison value")

      true ->
        validate_operand(rule, path, key, op, type)
    end
  end

  defp field_key?(nil), do: false
  defp field_key?(key), do: is_binary(key) or is_atom(key)

  defp validate_operand(rule, path, key, op, type) do
    # EdgeCondition uses ordinary membership even when the comparison has a date type.
    type = if op in [:in, "in"], do: nil, else: type
    key = to_string(key)

    validation =
      EdgeCondition.changeset(%{
        field: String.trim(key),
        op: op,
        value: field(rule, :value),
        type: type
      })

    case validation do
      %{valid?: true} ->
        :ok

      %{errors: [{name, {reason, _}} | _]} ->
        invalid_definition(path, "#{name} #{reason}")
    end
  end

  defp invalid_definition(path, reason),
    do: {:error, "Invalid condition definition at #{path}: #{reason}"}

  defp only_fields?(rule, fields) do
    keys =
      Enum.map(Map.keys(rule), fn
        key when is_atom(key) -> Atom.to_string(key)
        key -> key
      end)

    Enum.uniq(keys) == keys and keys -- Enum.map(fields, &Atom.to_string/1) == []
  end

  defp normalize_match(match) when match in [:all, "all"], do: :all
  defp normalize_match(match) when match in [:any, "any"], do: :any
  defp normalize_match(_match), do: nil

  defp group?(rule), do: has_field?(rule, :match) or has_field?(rule, :conditions)

  defp evaluate(input, params, context, match, conditions) do
    on_fail = normalize_on_fail(field(params, :on_fail))
    eval_map = eval_map(input, context)

    failed = failed_rules(match, conditions, eval_map, context[:config])
    passed = failed == [] and (match == :all or conditions != [])

    Logger.debug("[condition] evaluated",
      run_id: Map.get(context, :run_id),
      step_name: Map.get(context, :step_name),
      failed: length(failed)
    )

    cond do
      # Routing mode (`:continue`) emits ONLY the routing signal. Passing a generic
      # `input` through would clobber a downstream node's own `input` param (e.g.
      # RunAgent's prompt template), since the fact wins on a key collision. The
      # evaluated data stays reachable downstream via cascade (`<node>.input.*`) and
      # the persistent `start.*` namespace — node evaluates, edges route.
      on_fail == :continue ->
        {:ok, routing_result(passed, failed)}

      passed ->
        {:ok, %{passed: true, input: input}}

      true ->
        {:error, "Condition not met: " <> describe_failures(match, failed, eval_map)}
    end
  end

  defp failed_rules(match, conditions, eval_map, config) do
    conditions
    |> Enum.reduce_while([], fn rule, failures ->
      case failed_rule(rule, eval_map, config) do
        nil when match == :any -> {:halt, []}
        nil -> {:cont, failures}
        failed -> {:cont, [failed | failures]}
      end
    end)
    |> Enum.reverse()
  end

  defp failed_rule(rule, eval_map, config) do
    if group?(rule) do
      match = normalize_match(field(rule, :match))

      case failed_rules(match, field(rule, :conditions), eval_map, config) do
        [] -> nil
        failures -> %{"match" => Atom.to_string(match), "conditions" => failures}
      end
    else
      unless condition_passes?(rule, eval_map, config), do: rule
    end
  end

  defp routing_result(true, _failed), do: %{passed: true}
  defp routing_result(false, failed), do: %{passed: false, failed_conditions: failed}

  defp describe_failures(:any, [], _eval_map), do: "no alternatives were configured"

  defp describe_failures(match, failed, eval_map) do
    clauses =
      Enum.map_join(failed, "; ", fn rule ->
        if group?(rule) do
          group_match = normalize_match(field(rule, :match))

          "#{group_match} of (#{describe_failures(group_match, field(rule, :conditions), eval_map)})"
        else
          describe_failure(rule, eval_map)
        end
      end)

    if match == :any, do: "none matched: " <> clauses, else: clauses
  end

  # Builds one human-readable clause per failed condition, e.g.
  # `position must equal "CFO" but was "CTO"`. Names the field, what was expected,
  # and the actual value, so the run-view error is self-explanatory.
  defp describe_failure(condition, eval_map) do
    field = field(condition, :key)
    op = (field(condition, :op) || :eq) |> to_op()
    type = field(condition, :type)
    expected = field(condition, :value)
    actual = actual_value(condition, eval_map, op)

    if type in ["date", "datetime"] and op not in [:empty, :not_empty] do
      "#{field} #{date_op_phrase(op)} #{render(expected)} but was #{render(actual)}"
    else
      phrase(field, op, expected, actual)
    end
  end

  defp actual_value(condition, eval_map, op) do
    case comparison_value(condition, eval_map, op) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp phrase(field, :not_empty, _expected, _actual), do: "#{field} must not be empty"

  defp phrase(field, :empty, _expected, actual),
    do: "#{field} must be empty but was #{render(actual)}"

  defp phrase(field, op, expected, actual),
    do: "#{field} #{op_phrase(op)} #{render(expected)} but was #{render(actual)}"

  defp op_phrase(:eq), do: "must equal"
  defp op_phrase(:neq), do: "must not equal"
  defp op_phrase(:gt), do: "must be greater than"
  defp op_phrase(:lt), do: "must be less than"
  defp op_phrase(:gte), do: "must be at least"
  defp op_phrase(:lte), do: "must be at most"
  defp op_phrase(:in), do: "must be one of"
  defp op_phrase(:contains), do: "must contain"
  defp op_phrase(op), do: "must satisfy #{op}"

  # Date/datetime conditions read more naturally as before/after than gt/lt.
  defp date_op_phrase(:eq), do: "must be"
  defp date_op_phrase(:neq), do: "must not be"
  defp date_op_phrase(:gt), do: "must be after"
  defp date_op_phrase(:lt), do: "must be before"
  defp date_op_phrase(:gte), do: "must be on or after"
  defp date_op_phrase(:lte), do: "must be on or before"
  defp date_op_phrase(op), do: op_phrase(op)

  defp render(nil), do: "empty"
  defp render(value), do: inspect(value)

  # The map to evaluate conditions against:
  #   - an explicit `:input` map (mid-DAG: the upstream node delivered it), used as-is;
  #   - an explicit `:input` **string** — a dotted reference (e.g.
  #     `"build_history.metadata"`) resolved against the run cascade. Node params are
  #     NOT resolved by the engine (only edge mappings are), and a Condition must keep
  #     its own `input` param to be scheduled/fire, so a reference authored on the node
  #     lands here as a raw string; resolve it so keys read the real map instead of
  #     missing against the bare string (which pins `passed` to false);
  #   - absent → the incoming fact at root (first node off a trigger), minus this
  #     action's own config keys.
  # The persistent `start` namespace rides along via the cascade in every case and is
  # reachable through `start.<field>` dotted keys.
  defp resolve_input(params, context) do
    case Map.fetch(params, :input) do
      {:ok, ref} when is_binary(ref) -> resolve_reference(ref, context)
      {:ok, input} -> input
      :error -> root_input(params)
    end
  end

  defp root_input(params),
    do: Map.drop(params, [:conditions, :on_fail, :match, "conditions", "on_fail", "match"])

  # Resolve the original input or a dotted reference against the run cascade.
  # Unresolved references retain their literal value.
  defp resolve_reference("start", context) do
    case FactLookup.fetch(cascade(context), "start") do
      {:ok, value} -> value
      :error -> "start"
    end
  end

  defp resolve_reference(ref, context) do
    case FactLookup.fetch(%{__cascade__: cascade(context)}, ref) do
      {:ok, value} -> value
      :error -> ref
    end
  end

  # The evaluation map is the resolved input augmented with the run's `__cascade__`
  # (handed through `context` by `StepRunner`), so a condition `key` can reference a
  # node-qualified result (`store_context.record.id`) or the persistent `start.*`
  # namespace — not just a top-level key. The original `input` is returned to callers
  # unchanged; only this lookup view carries the cascade.
  defp eval_map(input, context) when is_map(input) do
    case cascade(context) do
      cascade when is_map(cascade) and map_size(cascade) > 0 ->
        Map.put(input, :__cascade__, cascade)

      _ ->
        input
    end
  end

  defp eval_map(input, _context), do: input

  # `context` is always the action context map injected by `StepRunner` (or `%{}`).
  defp cascade(context),
    do: Map.get(context, :__cascade__) || Map.get(context, "__cascade__") || %{}

  # `on_fail` arrives as an atom (direct calls / tests) or a string (authored in
  # JSONB — `DagBuilder.atomize_keys` atomizes keys but leaves values as strings).
  # Accept both; default to `:halt` when absent or unrecognized.
  defp normalize_on_fail(value) when value in [:continue, "continue"], do: :continue
  defp normalize_on_fail(_value), do: :halt

  defp condition_passes?(condition, eval_map, config) do
    op = (field(condition, :op) || :eq) |> to_op()
    opts = [type: field(condition, :type), config: config]

    case comparison_value(condition, eval_map, op) do
      {:ok, actual} -> EdgeCondition.evaluate(op, actual, field(condition, :value), opts)
      :error -> false
    end
  end

  defp comparison_value(condition, eval_map, op) do
    case FactLookup.fetch(eval_map, field(condition, :key)) do
      {:ok, nil} when op == :neq -> fallback_value(condition, op)
      {:ok, _} = found -> found
      :error -> fallback_value(condition, op)
    end
  end

  defp fallback_value(condition, op) do
    case field(condition, :default) do
      nil when op in [:empty, :not_empty] -> {:ok, nil}
      nil -> :error
      value -> {:ok, value}
    end
  end

  defp field(map, key, default \\ nil),
    do: Map.get(map, Atom.to_string(key), Map.get(map, key, default))

  defp has_field?(map, key), do: Map.has_key?(map, key) or Map.has_key?(map, Atom.to_string(key))

  defp to_op(op) when is_atom(op), do: op
  defp to_op(op) when is_binary(op), do: String.to_existing_atom(op)
end
