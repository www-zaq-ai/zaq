defmodule Zaq.Agent.Tools.ActionContract do
  @moduledoc """
  Resolves registered Action keys and prepares Jido instructions from external
  (JSON, string-keyed) parameters.

  It owns three separate responsibilities:

    * `normalize/2` - schema-type aware key/value normalization. Dispatch over
      NimbleOptions, Zoi and JSON Schema is delegated to
      `Jido.Action.Tool.convert_params_using_schema/2` (known string keys become
      existing atoms, unknown keys are preserved, no atoms are created). On top
      of that it rehydrates atom enums, which Jido does not do: a validated
      param such as `level: :info` becomes `"info"` after a JSON round trip, so
      top-level string values of Nimble `{:in, atoms}` and Zoi atom `enum`
      fields are mapped back to the matching existing atom.
    * `validate/2` - normalization plus the action's own `validate_params/1`.
      It never calls `run/2`, so it is safe for scheduling and previews.
    * `prepare/4` - prepares a `Jido.Instruction` from a resolved Action.
    * `execute/4` - preparation plus `Jido.Exec.run/1`. Jido owns execution
      defaults, timeouts, retries and output validation; this module does not
      re-validate or re-implement them. Nested invocations inherit an optional
      `:on_tool_event` callback and receive their own `:tool_call_id` and
      `:tool_invocation_path`. Without a callback the default sends lifecycle
      events to `:tool_event_sink` using Jido's native request/run correlation.
       Missing tracing context keeps execution untraced. Trace failures never
       replace the Action result; workflow callbacks record synchronously.

  `Zaq.Contracts.ActionInvocation` owns the shared identity mapping;
  `Zaq.Agent.TraceEvidence` prepares metadata or artifact-bearing evidence.

  `Zaq.Agent.Tools.Registry` owns the native tool allowlist. Resolving a key
  does not authorize execution. Callers with an already resolved module or
  catalog entry can prepare it directly without making it a registered tool.

  Errors are returned, never raised, for unloadable modules and modules that do
  not implement `validate_params/1`: `{:error, {:invalid_action, module, reason}}`.
  Validation failures are returned exactly as the action / Jido produce them.

  `Zaq.Engine.Workflows.StepRunner` uses `prepare/4` before executing via
  `Jido.Exec` so the persisted workflow step remains the root of its trace.
  New actions do not need a particular schema format: all three are supported.
  """

  alias Jido.Action.Catalog.Entry
  alias Jido.Action.Schema, as: ActionSchema
  alias Jido.Action.Tool
  alias Jido.AI.Request.Stream, as: RequestStream
  alias Jido.AI.Runtime.Event
  alias Jido.AI.ToolAdapter
  alias Jido.Instruction
  alias Zaq.ActionCatalog
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Agent.TraceEvidence
  alias Zaq.Contracts.ActionInvocation

  require Logger

  @type error :: {:invalid_action, module(), term()}

  @doc """
  Resolves a registered Action and returns its canonical key.

  `:registered` accepts live aliases. `:stored` accepts native tool keys and
  exact catalog references so persisted invocations cannot follow an alias.
  """
  @spec resolve(term(), :registered | :stored) ::
          {:ok, String.t(), ToolAdapter.tool()} | {:error, term()}
  def resolve(key, mode) when is_binary(key) and mode in [:registered, :stored] do
    case Registry.native_module(key) do
      nil -> resolve_catalog(key, mode)
      module -> {:ok, key, module}
    end
  end

  def resolve(key, mode) when mode in [:registered, :stored], do: {:error, {:unknown_action, key}}

  defp resolve_catalog(key, :registered) do
    with {:ok, %Entry{id: id} = entry} <- ActionCatalog.resolve(key), do: {:ok, id, entry}
  end

  defp resolve_catalog(key, :stored) do
    case ActionCatalog.resolve_reference(key) do
      {:ok, entry} -> {:ok, key, entry}
      :not_catalog_reference -> {:error, {:unknown_action, key}}
      {:error, _} = error -> error
    end
  end

  @doc "Normalizes external params against the action's declared input schema."
  @spec normalize(module(), map()) :: {:ok, map()} | {:error, error()}
  def normalize(module, params) when is_atom(module) and is_map(params) do
    with :ok <- ensure_loaded(module) do
      schema = module.schema()

      {:ok,
       params
       |> Tool.convert_params_using_schema(schema)
       |> rehydrate_enums(schema)}
    end
  end

  @doc """
  Normalizes and validates params with the action's own `validate_params/1`.

  Never executes the action.
  """
  @spec validate(ToolAdapter.tool(), map()) :: {:ok, map()} | {:error, term()}
  def validate(%Entry{input_schema: schema, metadata: %{prepare_params: prepare}}, params)
      when is_function(prepare, 2) and is_map(params),
      do: prepare.(schema, params)

  def validate(%Entry{} = entry, params) when is_map(params) do
    with {:ok, _} <- ReqLLM.Schema.validate(params, ToolAdapter.parameter_schema(entry)),
         do: {:ok, params}
  end

  def validate(module, params) when is_atom(module) and is_map(params) do
    with :ok <- ensure_loaded(module),
         :ok <- ensure_validatable(module),
         {:ok, normalized} <- normalize(module, params) do
      module.validate_params(normalized)
    end
  end

  @doc "Prepares a resolved Action for `Jido.Exec.run/1`."
  @spec prepare(ToolAdapter.tool(), map(), map(), keyword()) ::
          {:ok, Instruction.t()} | {:error, term()}
  def prepare(%Entry{} = entry, params, context, opts) do
    with {:ok, params} <- validate(entry, params),
         {:ok, params} <- normalize(entry.module, params) do
      context =
        context |> clear_entry_id() |> Map.put(:tool_entry_id, ToolAdapter.entry_id(entry))

      {:ok,
       %Instruction{
         action: entry.module,
         params: params,
         context: context,
         opts: entry_opts(entry, opts)
       }}
    end
  end

  def prepare(module, params, context, opts) when is_atom(module) do
    with {:ok, params} <- normalize(module, params) do
      {:ok,
       %Instruction{action: module, params: params, context: clear_entry_id(context), opts: opts}}
    end
  end

  @doc "Whether the Action requires confidential invocation and storage."
  def confidential?(%Entry{metadata: %{confidential: true}}), do: true
  def confidential?(_action), do: false

  defp entry_opts(entry, opts) do
    opts =
      if ToolAdapter.single_attempt?(entry), do: Keyword.put(opts, :max_retries, 0), else: opts

    opts =
      case ToolAdapter.execution_timeout(entry) do
        nil ->
          opts

        timeout ->
          Keyword.update(opts, :timeout, timeout, fn
            limit when is_integer(limit) and limit > 0 -> min(limit, timeout)
            _ -> timeout
          end)
      end

    if confidential?(entry),
      do: Keyword.merge(opts, log_level: :emergency, telemetry: :silent),
      else: opts
  end

  defp clear_entry_id(context) do
    reserved = [:tool_entry_id, "tool_entry_id"]

    Enum.reduce([:tool_context, "tool_context"], Map.drop(context, reserved), fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, nested} when is_map(nested) -> Map.put(acc, key, Map.drop(nested, reserved))
        _ -> acc
      end
    end)
  end

  @doc """
  Prepares and executes the Action through `Jido.Exec.run/1`.

  Returns Jido's result envelope unchanged.

  Set `trace_payload: false` for an internal Action whose arguments and result
  must not leave the caller. Lifecycle, identity and outcome are still traced.
  """
  @spec execute(ToolAdapter.tool(), map(), map(), keyword()) :: term()
  def execute(action, params, context \\ %{}, opts \\ []) when is_map(params) do
    {trace_payload?, opts} = Keyword.pop(opts, :trace_payload, true)
    trace_payload? = trace_payload? and not confidential?(action)

    case invocation(context) do
      nil ->
        execute_action(action, params, context, opts)

      invocation ->
        execute_traced(
          action,
          params,
          context,
          opts,
          Map.put(invocation, :trace_payload?, trace_payload?)
        )
    end
  end

  defp execute_action(action, params, context, opts) do
    with {:ok, instruction} <- prepare(action, params, context, opts) do
      Jido.Exec.run(instruction)
    end
  end

  defp execute_traced(module, params, context, opts, invocation) do
    started = System.monotonic_time(:millisecond)
    context = Map.merge(context, Map.take(invocation, [:tool_call_id, :tool_invocation_path]))
    emit(invocation, module, :tool_started, %{arguments: params})

    try do
      result = execute_action(module, params, context, opts)
      complete(invocation, module, result, started)
      result
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        complete(invocation, module, {:error, %{exception_kind: kind}}, started)
        :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp invocation(%{tool_call_id: id} = context) when is_binary(id) and byte_size(id) > 0 do
    path = Map.get(context, :tool_invocation_path, [id])

    with true <- ActionInvocation.valid_path?(path, id),
         {callback, artifacts?} <- destination(context) do
      child_path = path ++ [Ecto.UUID.generate()]

      %{
        tool_call_id: ActionInvocation.id(child_path),
        tool_invocation_path: child_path,
        parent_id: id,
        request_id: Map.get(context, :request_id) || hd(path),
        run_id: Map.get(context, :run_id) || hd(path),
        callback: callback,
        artifacts?: artifacts?
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp invocation(_context), do: nil

  defp destination(%{on_tool_event: callback}) when is_function(callback, 1),
    do: {callback, false}

  defp destination(%{on_tool_event: callback}) when not is_nil(callback), do: nil

  defp destination(%{tool_event_sink: {:pid, pid}, request_id: request, run_id: run})
       when is_pid(pid) and is_binary(request) and is_binary(run),
       do: {fn event -> RequestStream.send_event({:pid, pid}, event) end, true}

  defp destination(_context), do: nil

  defp complete(invocation, module, result, started) do
    {outcome, evidence} = result_evidence(result)

    emit(invocation, module, :tool_completed, %{
      result: evidence,
      outcome: outcome,
      duration_ms: max(System.monotonic_time(:millisecond) - started, 0)
    })
  end

  defp result_evidence({:ok, payload}), do: {"succeeded", {:ok, payload, []}}
  defp result_evidence({:error, reason}), do: {"failed", {:error, reason, []}}
  defp result_evidence({:ok, _, _} = result), do: {"succeeded", result}
  defp result_evidence({:error, _, _} = result), do: {"failed", result}
  defp result_evidence(result), do: {"unknown", result}

  defp emit(invocation, module, kind, data) do
    tool_name = action_name(module)

    data =
      data
      |> trace_payload(invocation.trace_payload?)
      |> Map.new(fn {key, value} ->
        evidence =
          case key do
            :arguments -> TraceEvidence.arguments(tool_name, value)
            :result when invocation.artifacts? -> TraceEvidence.result(value)
            _ -> TraceEvidence.metadata(value)
          end

        {key, evidence}
      end)
      |> Map.merge(%{
        invocation_path: invocation.tool_invocation_path,
        parent_id: invocation.parent_id,
        origin: "zaq_action"
      })

    event =
      Event.new(%{
        kind: kind,
        seq: 0,
        iteration: 0,
        request_id: invocation.request_id,
        run_id: invocation.run_id,
        tool_call_id: invocation.tool_call_id,
        tool_name: tool_name,
        data: data
      })

    case invocation.callback.(event) do
      {:error, _} -> trace_failure()
      _ -> :ok
    end
  rescue
    _ -> trace_failure()
  catch
    _, _ -> trace_failure()
  end

  defp trace_payload(data, false), do: Map.drop(data, [:arguments, :result])
  defp trace_payload(data, _enabled), do: data

  defp action_name(%Entry{name: name}), do: name

  defp action_name(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :name, 0),
      do: module.name(),
      else: Atom.to_string(module)
  end

  defp trace_failure, do: Logger.warning("Nested Action trace delivery failed")

  defp ensure_loaded(module) do
    case Code.ensure_loaded(module) do
      {:module, ^module} -> :ok
      {:error, reason} -> {:error, {:invalid_action, module, reason}}
    end
  end

  defp ensure_validatable(module) do
    if function_exported?(module, :validate_params, 1),
      do: :ok,
      else: {:error, {:invalid_action, module, :missing_validate_params}}
  end

  defp rehydrate_enums(params, schema) do
    enums = atom_enums(schema, ActionSchema.schema_type(schema))

    Map.new(params, fn
      {key, value} when is_atom(key) and is_binary(value) ->
        {key, rehydrate(value, Map.get(enums, key))}

      pair ->
        pair
    end)
  end

  defp rehydrate(value, allowed) when is_list(allowed) do
    Enum.find(allowed, value, &(is_atom(&1) and Atom.to_string(&1) == value))
  end

  defp rehydrate(value, _allowed), do: value

  # Returns %{field => allowed_atoms_and_other_values} for top-level enum fields.
  defp atom_enums(schema, :nimble) do
    for {key, opts} <- schema,
        is_list(opts),
        {:in, allowed} <- [opts[:type]],
        is_list(allowed),
        into: %{} do
      {key, allowed}
    end
  end

  defp atom_enums(%{fields: fields}, :zoi) when is_list(fields) or is_map(fields) do
    for {key, field} <- fields, is_atom(key), allowed = zoi_atom_enum(field), into: %{} do
      {key, allowed}
    end
  end

  defp atom_enums(_schema, _type), do: %{}

  defp zoi_atom_enum(%Zoi.Types.Enum{enum_type: :atom, values: values}),
    do: Enum.map(values, fn {key, _value} -> key end)

  defp zoi_atom_enum(%{inner: %_{} = inner}), do: zoi_atom_enum(inner)
  defp zoi_atom_enum(_other), do: nil
end
