defmodule Zaq.NodeRouter do
  @moduledoc """
  Cross-role event router for single-node and multi-node deployments.

  Responsibilities:

  - Resolve the target node for a role from the role -> supervisor mapping.
  - Dispatch `%Zaq.Event{}` hops to role boundary APIs (`Zaq.<Role>.Api`).
  - Support both sync and async hop execution.
  - Support multi-hop event chains by recursively dispatching returned
    `next_hop` values.

  Trusted callers carrying secrets set `opts: [confidential: true]`. These hops still
  route normally but are never published to the workflow trigger stream, and async
  failures are sanitized. The flag must remain on subsequent hops; it does not
  authenticate the caller.

  Confidential hops may set `:rpc_timeout_ms` to bound the combined wait for
  remote discovery and execution. This does not cancel work already delivered.

  This module does not own service business logic; each role API handles its
  own actions.

  ## Event-first example

      event = Zaq.Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo)
      routed_event = NodeRouter.dispatch(event)
      routed_event.response

  """

  use Boundary, top_level?: true, deps: [Zaq]

  @behaviour Zaq.NodeRouter.Behaviour

  require Logger

  alias Zaq.{Event, EventHop}

  @discovery_rpc_timeout 30_000
  @execution_rpc_timeout :infinity
  @pubsub Zaq.PubSub
  @trigger_topic "node_router:events"

  @supervisor_map %{
    agent: Zaq.Agent.Supervisor,
    ingestion: Zaq.Ingestion.Supervisor,
    storage: Zaq.Storage.Supervisor,
    channels: Zaq.Channels.Supervisor,
    engine: Zaq.Engine.Supervisor,
    bo: ZaqWeb.Endpoint
  }

  @role_api_map %{
    agent: Zaq.Agent.Api,
    ingestion: Zaq.Ingestion.Api,
    storage: Zaq.Storage.Api,
    channels: Zaq.Channels.Api,
    engine: Zaq.Engine.Api,
    bo: Zaq.Bo.Api
  }

  @doc """
  Returns the supervisor map. Used by ServiceUnavailable component
  and other modules that need to check role → supervisor mapping.
  """
  def supervisor_map, do: @supervisor_map

  @doc """
  Dispatches an event to the node that owns `event.next_hop.destination`.

  Always returns a `%Zaq.Event{}` for both sync and async hop types.
  """
  @spec dispatch(Event.t()) :: Event.t()
  def dispatch(%Event{} = event), do: dispatch(event, %{})

  @doc """
  Synchronously dispatches one event to every discovered node owning its target role.

  Discovery or zero-target failures are explicit. The returned events are the
  acknowledgments from each target; callers define which application responses count
  as success.
  """
  @spec dispatch_all(Event.t()) :: {:ok, [Event.t()]} | {:error, term()}
  def dispatch_all(%Event{} = event), do: dispatch_all(event, %{})

  @spec dispatch_all(Event.t(), map()) :: {:ok, [Event.t()]} | {:error, term()}
  def dispatch_all(
        %Event{next_hop: %EventHop{destination: role, target_node: nil}} = event,
        runtime
      )
      when is_map(runtime) do
    broadcast_event(event)
    {event, hop_type} = consume_current_hop(event)

    with :sync <- hop_type,
         {:ok, targets} <- discover_nodes(Map.fetch!(@supervisor_map, role), runtime),
         false <- targets == [] do
      dispatch_ctx = %{
        event: event,
        action: action_for(event),
        api_module: Map.fetch!(@role_api_map, role),
        current: current_node(runtime),
        role: role,
        runtime: runtime
      }

      {:ok,
       Enum.map(targets, fn target ->
         dispatch_ctx
         |> Map.put(:target, target)
         |> do_dispatch_sync()
       end)}
    else
      :async -> {:error, {:invalid_fanout, :async_hop}}
      true -> {:error, {:service_unavailable, role}}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, {:node_discovery_failed, role}}
  catch
    _, _ -> {:error, {:node_discovery_failed, role}}
  end

  def dispatch_all(%Event{}, _runtime),
    do: {:error, {:invalid_event, :missing_or_invalid_next_hop}}

  @doc """
  Publishes an event to the workflow trigger stream without routing it.

  This is for events that should be observable by `Zaq.Engine.EventRegistry`
  even when no role API should handle the event.
  """
  @spec fire(Event.t()) :: Event.t()
  def fire(%Event{} = event), do: broadcast_event(event)

  @doc """
  Routes an event with local runtime overrides. `:async_task_supervisor` selects
  the task supervisor for async hops; it is not carried on the Event.
  """
  @spec dispatch(Event.t(), map()) :: Event.t()
  def dispatch(%Event{next_hop: %EventHop{destination: role}} = event, runtime)
      when is_map(runtime) do
    broadcast_event(event)
    {:ok, dispatch_ctx} = prepare_dispatch(event, role, runtime)
    do_dispatch(dispatch_ctx)
  end

  def dispatch(%Event{} = event, _runtime) do
    %{event | response: {:error, {:invalid_event, :missing_or_invalid_next_hop}}}
  end

  @doc """
  Calls mod.fun(args) on the node running the given service role.
  Returns `{:error, {:service_unavailable, role}}` when no node owns the role.

  Temporary compatibility wrapper for existing implementations while migrating
  to `dispatch/1`.
  """
  def invoke(role, mod, fun, args) do
    invoke(role, mod, fun, args, %{})
  end

  def invoke(role, mod, fun, args, runtime) when is_map(runtime) do
    _ = Map.fetch!(@supervisor_map, role)

    event =
      Event.new(
        %{module: mod, function: fun, args: args},
        role,
        opts: [action: :invoke]
      )

    dispatch(event, runtime)
    |> unwrap_call_response()
  end

  @doc """
  Returns the node where the given supervisor is running.
  Checks local node first, then all connected peers.
  Returns nil if not found anywhere.
  """
  def find_node(supervisor) do
    find_node(supervisor, %{})
  end

  @doc """
  Returns the node where the given supervisor is running, consulting the
  provided runtime map for node/peer overrides. Used in tests and internally.
  """
  def find_node(supervisor, runtime) when is_map(runtime) do
    current = current_node(runtime)
    all_nodes = [current | node_list(runtime)]
    Enum.find(all_nodes, &supervisor_running?(&1, supervisor, runtime))
  end

  defp discover_nodes(supervisor, runtime) do
    current = current_node(runtime)

    with local <- local_supervisor_node(current, supervisor, runtime) do
      runtime
      |> node_list()
      |> Enum.reduce_while(
        {:ok, local},
        &discover_remote_node(&1, &2, supervisor, runtime)
      )
      |> case do
        {:ok, nodes} -> {:ok, Enum.reverse(nodes)}
        error -> error
      end
    end
  end

  defp local_supervisor_node(current, supervisor, runtime) do
    if is_pid(whereis(runtime, supervisor)), do: [current], else: []
  end

  defp discover_remote_node(target, {:ok, found}, supervisor, runtime) do
    case rpc_call(runtime, target, Process, :whereis, [supervisor], @discovery_rpc_timeout) do
      pid when is_pid(pid) -> {:cont, {:ok, [target | found]}}
      nil -> {:cont, {:ok, found}}
      _ -> {:halt, {:error, {:node_discovery_failed, target}}}
    end
  end

  defp supervisor_running?(n, supervisor, runtime) do
    if n == current_node(runtime) do
      whereis(runtime, supervisor) != nil
    else
      case rpc_call(runtime, n, Process, :whereis, [supervisor], @discovery_rpc_timeout) do
        {:badrpc, _} -> false
        nil -> false
        _pid -> true
      end
    end
  end

  defp current_node(runtime) do
    runtime
    |> Map.get(:current_node_fn, &node/0)
    |> then(& &1.())
  end

  defp node_list(runtime) do
    runtime
    |> Map.get(:node_list_fn, &Node.list/0)
    |> then(& &1.())
  end

  defp whereis(runtime, supervisor) do
    runtime
    |> Map.get(:whereis_fn, &Process.whereis/1)
    |> then(& &1.(supervisor))
  end

  defp rpc_call(%{rpc_deadline: deadline} = runtime, n, mod, fun, args, timeout) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0,
      do: do_rpc_call(runtime, n, mod, fun, args, min(timeout, remaining)),
      else: {:badrpc, :timeout}
  end

  defp rpc_call(runtime, n, mod, fun, args, timeout),
    do: do_rpc_call(runtime, n, mod, fun, args, timeout)

  defp do_rpc_call(runtime, n, mod, fun, args, timeout) do
    cond do
      callback = Map.get(runtime, :rpc_call_with_timeout_fn) ->
        callback.(n, mod, fun, args, timeout)

      callback = Map.get(runtime, :rpc_call_fn) ->
        callback.(n, mod, fun, args)

      true ->
        :rpc.call(n, mod, fun, args, timeout)
    end
  end

  defp async_start(runtime, fun) when is_function(fun, 0) do
    supervisor = Map.get(runtime, :async_task_supervisor, Zaq.TaskSupervisor)

    runtime
    |> Map.get(:async_start_fn, &Task.Supervisor.start_child(supervisor, &1))
    |> then(& &1.(fun))
  end

  defp action_for(%Event{opts: opts}) when is_list(opts) do
    case Keyword.get(opts, :action, :invoke) do
      action when is_atom(action) -> action
      _ -> :invoke
    end
  end

  defp action_for(_event), do: :invoke

  defp prepare_dispatch(%Event{} = event, role, runtime) when is_map(runtime) and is_atom(role) do
    supervisor = Map.fetch!(@supervisor_map, role)
    runtime = put_rpc_deadline(event, runtime)
    target = dispatch_target(event.next_hop.target_node, event, supervisor, runtime)
    {event, hop_type} = consume_current_hop(event)
    current = current_node(runtime)

    {:ok,
     %{
       event: event,
       action: action_for(event),
       hop_type: hop_type,
       api_module: Map.fetch!(@role_api_map, role),
       current: current,
       target: target,
       role: role,
       runtime: runtime
     }}
  end

  defp put_rpc_deadline(%Event{opts: opts} = event, runtime) when is_list(opts) do
    timeout = opts[:rpc_timeout_ms]

    if confidential?(event) and is_integer(timeout) and timeout > 0 do
      Map.put_new(runtime, :rpc_deadline, System.monotonic_time(:millisecond) + timeout)
    else
      runtime
    end
  end

  defp put_rpc_deadline(_event, runtime), do: runtime

  defp dispatch_target(nil, _event, supervisor, runtime), do: find_node(supervisor, runtime)

  defp dispatch_target(target, event, supervisor, runtime) do
    if confidential?(event), do: confidential_target(target, supervisor, runtime)
  end

  defp confidential_target(:only, supervisor, runtime) do
    case discover_nodes(supervisor, runtime) do
      {:ok, [target]} -> target
      _ -> nil
    end
  end

  defp confidential_target(target, supervisor, runtime)
       when is_atom(target) or is_binary(target) do
    runtime
    |> then(&[current_node(&1) | node_list(&1)])
    |> Enum.find(fn candidate ->
      (candidate == target or Atom.to_string(candidate) == target) and
        supervisor_running?(candidate, supervisor, runtime)
    end)
  end

  defp confidential_target(_target, _supervisor, _runtime), do: nil

  defp do_dispatch(%{target: nil, event: event, role: role}) do
    %{event | response: {:error, {:service_unavailable, role}}}
  end

  defp do_dispatch(%{hop_type: :sync} = dispatch_ctx) do
    dispatch_ctx
    |> do_dispatch_sync()
    |> continue_dispatch(dispatch_ctx.runtime)
  end

  defp do_dispatch(%{hop_type: :async} = dispatch_ctx) do
    started =
      start_dispatch_task(dispatch_ctx, fn ->
        routed_event =
          do_dispatch_sync(dispatch_ctx)
          |> continue_dispatch(dispatch_ctx.runtime)

        log_async_failure(routed_event, dispatch_ctx)

        :ok
      end)

    track_dispatch(dispatch_ctx.event, started)
  end

  defp start_dispatch_task(dispatch_ctx, fun) do
    if dispatch_ctx.event.opts[:track_dispatch] do
      try do
        async_start(dispatch_ctx.runtime, fun)
      rescue
        _ -> {:error, :dispatch_unavailable}
      catch
        :exit, _ -> {:error, :dispatch_unavailable}
      end
    else
      async_start(dispatch_ctx.runtime, fun)
    end
  end

  defp track_dispatch(%Event{opts: opts} = event, started) do
    if Keyword.get(opts, :track_dispatch, false) do
      case started do
        {:ok, pid} -> %{event | assigns: Map.put(event.assigns, :async_task_pid, pid)}
        _ -> %{event | response: {:error, :dispatch_unavailable}}
      end
    else
      event
    end
  end

  defp broadcast_event(%Event{} = event) do
    unless confidential?(event) do
      Phoenix.PubSub.broadcast(@pubsub, @trigger_topic, {:node_router_event, event})
    end

    event
  end

  defp do_dispatch_sync(%{
         event: event,
         api_module: api_module,
         action: action,
         current: current,
         target: target,
         runtime: runtime
       }) do
    if target == current do
      api_module.handle_event(event, action, nil)
    else
      case rpc_call(
             runtime,
             target,
             api_module,
             :handle_event,
             [event, action, nil],
             @execution_rpc_timeout
           ) do
        {:badrpc, reason} ->
          %{event | response: {:error, {:rpc_failed, target, reason}}}

        %Event{} = routed_event ->
          routed_event

        other ->
          %{event | response: {:error, {:invalid_event_response, target, other}}}
      end
    end
  end

  defp continue_dispatch(%Event{next_hop: %EventHop{}} = event, runtime),
    do: dispatch(event, runtime)

  defp continue_dispatch(%Event{} = event, _runtime), do: event

  defp unwrap_call_response(%Event{response: {:error, {:rpc_failed, _, _}} = error}), do: error
  defp unwrap_call_response(%Event{response: response}), do: response

  defp log_async_failure(%Event{response: {:error, reason}} = event, dispatch_ctx) do
    confidential? = confidential?(event)
    reason = if confidential?, do: :confidential_dispatch_failed, else: reason
    event = if confidential?, do: %{event | request: nil}, else: event
    metadata = async_failure_metadata(event, dispatch_ctx)

    :telemetry.execute([:zaq, :node_router, :async, :failed], %{count: 1}, metadata)

    Logger.error(
      "[NodeRouter] async dispatch failed role=#{metadata.role} action=#{metadata.action} " <>
        "target=#{inspect(metadata.target)} trace_id=#{metadata.trace_id} " <>
        "provider=#{inspect(metadata.provider)} channel_id=#{inspect(metadata.channel_id)} " <>
        "request_id=#{inspect(metadata.request_id)} reason=#{inspect(reason)}"
    )
  end

  defp log_async_failure(%Event{}, _dispatch_ctx), do: :ok

  defp confidential?(%Event{opts: opts}) when is_list(opts),
    do: Keyword.get(opts, :confidential) == true

  defp confidential?(_event), do: false

  defp async_failure_metadata(%Event{} = event, dispatch_ctx) do
    request = event.request
    role = current_async_role(event)

    %{
      role: role,
      action: dispatch_ctx.action,
      target: dispatch_ctx.target,
      trace_id: event.trace_id,
      provider: request_field(request, :provider),
      channel_id: request_field(request, :channel_id),
      request_id: request_field(request, :request_id)
    }
  end

  defp request_field(request, key) when is_map(request) do
    Map.get(request, key) || Map.get(request, Atom.to_string(key))
  end

  defp request_field(_, _), do: nil

  defp current_async_role(%Event{hops: hops}) when is_list(hops) do
    case List.last(hops) do
      %EventHop{destination: destination} -> destination
      _ -> :unknown
    end
  end

  defp current_async_role(_), do: :unknown

  defp consume_current_hop(%Event{next_hop: %EventHop{} = next_hop, hops: hops} = event)
       when is_list(hops) do
    {%{event | next_hop: nil, hops: hops ++ [next_hop]}, next_hop.type}
  end

  defp consume_current_hop(%Event{} = event), do: {%{event | next_hop: nil}, :sync}
end

defmodule Zaq.NodeRouter.Behaviour do
  @moduledoc """
  Behaviour for NodeRouter implementations.

  Used for testing and alternative routing strategies.
  """
  @callback find_node(supervisor :: atom()) :: node() | nil
  @callback fire(Zaq.Event.t()) :: Zaq.Event.t()
  @callback dispatch(Zaq.Event.t()) :: Zaq.Event.t()
  @callback dispatch(Zaq.Event.t(), map()) :: Zaq.Event.t()
  @callback dispatch_all(Zaq.Event.t()) :: {:ok, [Zaq.Event.t()]} | {:error, term()}
  @callback dispatch_all(Zaq.Event.t(), map()) :: {:ok, [Zaq.Event.t()]} | {:error, term()}
end
