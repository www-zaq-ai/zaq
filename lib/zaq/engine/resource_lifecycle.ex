defmodule Zaq.Engine.ResourceLifecycle do
  @moduledoc """
  Tracks holders and admitted invocations for resource incarnations.

  Cleanup starts after the last holder releases the resource and its
  invocations settle. The cleanup destination owns the external operation.
  """

  use GenServer
  require Logger

  alias Zaq.Event
  alias Zaq.EventHop
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events

  require Events

  @cleanup_attempts 3
  @attempt_timeout 10_000
  @close_wait_timeout 35_000
  @abandon_grace 500
  @fence_retention 600_000

  @doc "Handles trusted lifecycle events at the Engine role boundary."
  @spec handle_event(Event.t(), atom()) :: Event.t()
  def handle_event(event, action) when Events.is_action(action) do
    response =
      if event.opts[:confidential] == true and authority?() do
        call(action, event.request)
      else
        {:error, :lifecycle_unavailable}
      end

    %{event | response: response}
  end

  defp authority? do
    case Zaq.Config.get(:zaq, :resource_lifecycle_engine_node, nil) do
      nil -> true
      configured -> configured in [node(), Atom.to_string(node())]
    end
  end

  defp call(action, request) do
    timeout = if action == :close_resource_attachment, do: @close_wait_timeout, else: 5_000
    GenServer.call(__MODULE__, {action, request}, timeout)
  catch
    :exit, _ -> {:error, :lifecycle_unavailable}
  end

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Process.send_after(self(), :prune, @fence_retention)
    {:ok, %{holders: %{}, resources: %{}, closed: %{}, retired: %{}, monitors: %{}, jobs: %{}}}
  end

  @impl true
  def handle_call(
        {:register_resource,
         %{
           resource: {type, id, generation} = key,
           holder: {holder_type, holder_id} = holder,
           cleanup_event: cleanup,
           owners: owners,
           invocation: invocation
         }},
        _from,
        state
      )
      when is_atom(type) and not is_nil(id) and
             (is_reference(generation) or (is_binary(generation) and byte_size(generation) > 0)) and
             is_atom(holder_type) and not is_nil(holder_id) and is_list(owners) do
    owners = MapSet.new(owners)

    with :ok <- allow_holder(state, holder, owners),
         :ok <- validate_cleanup(cleanup),
         {:ok, resource} <- open_resource(state, key, holder, cleanup, invocation),
         {:ok, state, resource} <- admit_use(state, resource, holder, invocation) do
      state = track_holder(state, holder, owners, identity(key))
      resource = %{resource | holders: MapSet.put(resource.holders, holder)}
      response = %{resource: resource.key, cleanup_event: resource.cleanup}
      {:reply, {:ok, response}, store(state, resource)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:settle_resource_use, %{resource: {_, _, _} = key, invocation: token, outcome: outcome}},
        _from,
        state
      )
      when outcome in [:keep, :release] do
    {:reply, :ok, settle(state, key, token, outcome)}
  end

  def handle_call({:release_resource, %{resource: {_, _, _} = key, holder: holder}}, _from, state) do
    {:reply, :ok, release(state, key, holder)}
  end

  def handle_call(
        {:close_resource_attachment, %{identity: {_, _} = id, holder: holder}},
        from,
        state
      ) do
    case state.holders[holder] do
      %{resources: resources} ->
        if MapSet.member?(resources, id),
          do: close_attachment(state, state.resources[id], holder, from),
          else: {:reply, :ok, state}

      nil ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:finish_resource_holder, %{holder: {type, id} = holder}}, _from, state)
      when is_atom(type) and not is_nil(id) do
    {:reply, :ok, finish(state, holder)}
  end

  def handle_call(_, _from, state), do: {:reply, {:error, :invalid_lifecycle_event}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case state.monitors[ref] do
      {:holder, holder} -> {:noreply, finish(state, holder)}
      {:use, key, token} -> {:noreply, settle(state, key, token, :release)}
      nil -> {:noreply, complete_cleanup(state, ref, {:error, :cleanup_failed})}
    end
  end

  def handle_info({:cleanup, key}, state) do
    case state.resources[identity(key)] do
      %{key: ^key, status: :pending} = resource -> {:noreply, start_cleanup(state, resource)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:cleanup_timeout, ref}, state) do
    if job = state.jobs[ref], do: Process.exit(job.pid, :kill)
    {:noreply, state}
  end

  def handle_info({ref, result}, state) when is_reference(ref),
    do: {:noreply, complete_cleanup(state, ref, result)}

  def handle_info(:prune, state) do
    cutoff = now() - @fence_retention
    closed = Map.reject(state.closed, fn {_, at} -> at < cutoff end)
    retired = Map.reject(state.retired, fn {_, at} -> at < cutoff end)
    Process.send_after(self(), :prune, @fence_retention)
    {:noreply, %{state | closed: closed, retired: retired}}
  end

  defp allow_holder(state, holder, owners) do
    cond do
      Map.has_key?(state.closed, holder) ->
        {:error, :holder_closed}

      not Enum.all?(owners, &live_pid?/1) ->
        {:error, :invalid_owner}

      match?(%{owners: tracked} when tracked != owners, state.holders[holder]) ->
        {:error, :holder_conflict}

      true ->
        :ok
    end
  end

  defp live_pid?(pid) when is_pid(pid) and node(pid) == node(), do: Process.alive?(pid)
  defp live_pid?(pid) when is_pid(pid), do: node(pid) in Node.list(:connected)
  defp live_pid?(_), do: false

  defp validate_cleanup(%Event{
         next_hop: %EventHop{type: :sync, target_node: target},
         opts: opts,
         hops: []
       })
       when is_atom(target) and target not in [nil, :only] and is_list(opts) do
    action = opts[:action]

    if opts[:confidential] == true and is_atom(action) and
         action not in [nil, :invoke] and not Events.is_action(action),
       do: :ok,
       else: {:error, :invalid_cleanup_event}
  end

  defp validate_cleanup(_), do: {:error, :invalid_cleanup_event}

  defp open_resource(state, key, holder, cleanup, invocation) do
    if Map.has_key?(state.retired, key) do
      {:error, :stale_resource}
    else
      match_resource(state.resources[identity(key)], key, holder, cleanup, invocation)
    end
  end

  defp match_resource(nil, key, _, cleanup, _) do
    {:ok,
     %{
       key: key,
       cleanup: cleanup,
       holders: MapSet.new(),
       uses: %{},
       status: :open,
       attempts: 0,
       not_before: now(),
       waiter: nil
     }}
  end

  defp match_resource(%{status: status}, _, _, _, _) when status != :open,
    do: {:error, :resource_closing}

  defp match_resource(%{key: key} = resource, key, _, cleanup, _) do
    if cleanup_identity(resource.cleanup) == cleanup_identity(cleanup),
      do: {:ok, resource},
      else: {:error, :resource_conflict}
  end

  defp match_resource(resource, _, holder, _, {_, _}) do
    if MapSet.member?(resource.holders, holder),
      do: {:ok, resource},
      else: {:error, :resource_conflict}
  end

  defp match_resource(_, _, _, _, _), do: {:error, :resource_conflict}

  defp cleanup_identity(%Event{} = event),
    do:
      {event.next_hop.destination, event.next_hop.target_node, event.opts, event.request,
       event.actor}

  defp admit_use(state, resource, _, nil), do: {:ok, state, resource}

  defp admit_use(state, resource, holder, {token, pid})
       when is_reference(token) and is_pid(pid) do
    case resource.uses[token] do
      %{holder: ^holder, pid: ^pid} ->
        {:ok, state, resource}

      nil ->
        if live_pid?(pid) do
          ref = Process.monitor(pid)
          resource = put_in(resource.uses[token], %{holder: holder, pid: pid, monitor: ref})
          {:ok, put_in(state.monitors[ref], {:use, resource.key, token}), resource}
        else
          {:error, :invalid_invocation}
        end

      _ ->
        {:error, :invalid_invocation}
    end
  end

  defp admit_use(_, _, _, _), do: {:error, :invalid_invocation}

  defp track_holder(state, holder, owners, id) do
    case state.holders[holder] do
      nil ->
        refs = Enum.map(owners, &Process.monitor/1)
        monitors = Map.merge(state.monitors, Map.new(refs, &{&1, {:holder, holder}}))

        put_in(%{state | monitors: monitors}.holders[holder], %{
          resources: MapSet.new([id]),
          owners: owners,
          refs: refs
        })

      _ ->
        update_in(state.holders[holder].resources, &MapSet.put(&1, id))
    end
  end

  defp settle(state, key, token, outcome) do
    with %{key: ^key} = resource <- state.resources[identity(key)],
         {%{holder: holder, monitor: ref}, uses} <- Map.pop(resource.uses, token) do
      Process.demonitor(ref, [:flush])
      state = update_in(state.monitors, &Map.delete(&1, ref))
      resource = %{resource | uses: uses}

      case outcome do
        :keep -> queue_cleanup(state, resource)
        :release -> state |> store(defer_cleanup(resource)) |> release(key, holder)
      end
    else
      _ -> state
    end
  end

  # A Port owner going down initiates external termination but does not wait for it.
  defp defer_cleanup(resource),
    do: %{resource | not_before: max(resource.not_before, now() + @abandon_grace)}

  defp close_attachment(state, resource, holder, from) do
    if MapSet.size(resource.holders) == 1 do
      {:noreply, state |> store(%{resource | waiter: from}) |> release(resource.key, holder)}
    else
      {:reply, :ok, release(state, resource.key, holder)}
    end
  end

  defp release(state, key, holder) do
    case state.resources[identity(key)] do
      %{key: ^key} = resource ->
        state
        |> unlink_resource(holder, identity(key))
        |> queue_cleanup(%{resource | holders: MapSet.delete(resource.holders, holder)})

      _ ->
        state
    end
  end

  defp unlink_resource(state, holder, id) do
    if state.holders[holder],
      do: update_in(state.holders[holder].resources, &MapSet.delete(&1, id)),
      else: state
  end

  defp finish(state, holder) do
    state = update_in(state.closed, &Map.put_new(&1, holder, now()))

    case Map.pop(state.holders, holder) do
      {nil, _} ->
        state

      {%{resources: resources, refs: refs}, holders} ->
        Enum.each(refs, &Process.demonitor(&1, [:flush]))
        state = %{state | holders: holders, monitors: Map.drop(state.monitors, refs)}

        Enum.reduce(resources, state, fn id, acc ->
          release(acc, acc.resources[id].key, holder)
        end)
    end
  end

  defp queue_cleanup(state, %{status: status} = resource) when status in [:open, :draining] do
    case {MapSet.size(resource.holders), map_size(resource.uses)} do
      {0, 0} ->
        Process.send_after(self(), {:cleanup, resource.key}, max(0, resource.not_before - now()))
        store(state, %{resource | status: :pending})

      {0, _} ->
        store(state, %{resource | status: :draining})

      _ ->
        store(state, resource)
    end
  end

  defp queue_cleanup(state, resource), do: store(state, resource)

  defp start_cleanup(state, resource) do
    task =
      Task.Supervisor.async_nolink(__MODULE__.Tasks, fn ->
        NodeRouter.dispatch(resource.cleanup).response
      end)

    timer = Process.send_after(self(), {:cleanup_timeout, task.ref}, @attempt_timeout)
    job = %{id: identity(resource.key), pid: task.pid, timer: timer}

    state
    |> put_in([:jobs, task.ref], job)
    |> store(%{resource | status: :cleaning, attempts: resource.attempts + 1})
  end

  defp complete_cleanup(state, ref, result) do
    case Map.pop(state.jobs, ref) do
      {nil, _} ->
        state

      {%{id: id, timer: timer}, jobs} ->
        Process.cancel_timer(timer)
        Process.demonitor(ref, [:flush])
        resolve_cleanup(%{state | jobs: jobs}, state.resources[id], result)
    end
  end

  defp resolve_cleanup(state, resource, {:ok, _} = result), do: retire(state, resource, result)
  defp resolve_cleanup(state, resource, :ok), do: retire(state, resource, :ok)

  defp resolve_cleanup(state, %{attempts: @cleanup_attempts} = resource, _result) do
    Logger.warning("Resource cleanup exhausted for #{elem(resource.key, 0)}")
    retire(state, resource, {:error, :cleanup_failed})
  end

  defp resolve_cleanup(state, resource, _result) do
    Process.send_after(self(), {:cleanup, resource.key}, 250)
    store(state, %{resource | status: :pending})
  end

  defp retire(state, resource, result) do
    if resource.waiter, do: GenServer.reply(resource.waiter, result)

    state
    |> update_in([:resources], &Map.delete(&1, identity(resource.key)))
    |> put_in([:retired, resource.key], now())
  end

  defp store(state, resource), do: put_in(state.resources[identity(resource.key)], resource)
  defp identity({type, id, _incarnation}), do: {type, id}
  defp now, do: System.monotonic_time(:millisecond)
end
