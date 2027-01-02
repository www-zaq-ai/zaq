defmodule Zaq.Engine.Extension do
  @moduledoc """
  Engine-owned authenticated Extension stream and cached gateway liveness.

  A supervised reader performs blocking stream reads; bounded background writes
  keep snapshot reads independent of transport stalls. Health requires a recent,
  correlated gateway response on this stream, not merely an open TLS connection.
  Disconnects discard transient correlation; reconnect never replays operations.

  UI and reverse provider Actions require `validation.v1` on the same stream.
  """

  use GenServer

  alias Zaq.Contracts.ExternalPermission

  alias Zaq.Engine.Extension.{
    ActionProtocol,
    ActionSession,
    Client,
    Credentials,
    Enrollment,
    ExternalActionContext,
    Health,
    Protocol,
    ProviderAccessFailure,
    ProviderCatalog,
    ProviderCatalogSync,
    ProviderContracts,
    ProviderExchange,
    ProviderFailure,
    ProviderPermissions,
    Reader,
    Writer
  }

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    HandoverPair,
    HealthResponse,
    ReplacementHello
  }

  alias Zaq.Engine.Extension.UI.{Access, CatalogCache, Exchange, Scopes}

  @handover_setup_ms 10_000
  @drain_ms 120_000
  @enrollment_timeout_ms 30_000
  @ui_catalog_topic "extension:ui_catalog"
  @ui_bindings_topic "extension:ui_bindings"
  @provider_call_timeout 60_000

  @doc "Starts the node-local stream runtime without waiting for the gateway."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Reads cached health. A missing or unresponsive Engine runtime is unreachable."
  @spec snapshot(keyword()) :: Health.t()
  def snapshot(opts \\ []) do
    GenServer.call(runtime(opts), :snapshot, 500)
  catch
    :exit, _ -> %Health{status: :unreachable, reason: :runtime_unavailable}
  end

  @doc "Sends one typed enrollment control request for a caller authorized by the Engine API."
  @spec enrollment(atom(), map(), keyword()) :: {:ok, map()} | {:error, atom() | map()}
  def enrollment(operation, params, opts \\ []) do
    with {:ok, request} <- Enrollment.request(operation, params) do
      deadline = System.monotonic_time(:millisecond) + @enrollment_timeout_ms

      GenServer.call(
        runtime(opts),
        {:enrollment, deadline, request},
        @enrollment_timeout_ms + 1_000
      )
    end
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> {:error, :outcome_unknown}
  end

  @doc "Reads the validated catalog for the current Engine stream without starting discovery."
  def ui_catalog(opts \\ []) do
    GenServer.call(runtime(opts), :ui_catalog, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Reads the current validated provider directory for trusted Engine consumers."
  def provider_catalog(opts \\ []) do
    GenServer.call(runtime(opts), :provider_catalog, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Reads definitions and Action links from the current authoritative publication."
  def provider_permission_snapshot(opts \\ []) do
    GenServer.call(runtime(opts), :provider_permission_snapshot, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Checks that an admitted inbound Action still belongs to the active provider stream."
  def provider_origin(runtime, generation) when is_pid(runtime) and is_reference(generation) do
    GenServer.call(runtime, {:provider_origin, generation}, 500)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def provider_origin(_runtime, _generation), do: {:error, :unavailable}

  @doc "Executes one Action after the Engine caller has authorized the exact target and context."
  def provider_execute(target, params, context, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + @provider_call_timeout
    mode = Keyword.get(opts, :mode, :SYNC)
    server = runtime(opts)
    {authorize, target} = Map.pop(target, :authorize)
    target = Map.put(target, :source_authorized?, is_function(authorize, 0))

    server
    |> GenServer.call(
      {:provider_execute, target, params, context, mode, deadline},
      @provider_call_timeout + 1_000
    )
    |> disclose_provider_result(authorize, server)
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> {:error, :outcome_unknown}
  end

  defp disclose_provider_result({:ok, _} = result, authorize, _server)
       when is_function(authorize, 0) do
    if authorize.() == :ok, do: result, else: {:error, :outcome_unknown}
  end

  defp disclose_provider_result(
         {:error, %ProviderFailure{disclosure: {_, _} = token} = failure},
         authorize,
         server
       ) do
    if authorize.() == :ok and current_provider_reply?(server, token) do
      {:error, %{failure | disclosure: nil}}
    else
      {:error, ProviderFailure.reason(failure)}
    end
  end

  defp disclose_provider_result(
         {:error, {:provider_permission_denied, publication, token, denial}},
         authorize,
         server
       ) do
    with :ok <- authorize.(),
         true <- ProviderContracts.current_publication?(publication),
         true <- current_provider_reply?(server, token) do
      {:error, denial}
    else
      {:error, :action_not_authorized} = error -> error
      _ -> ProviderAccessFailure.failure(:authorization_unavailable)
    end
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      ProviderAccessFailure.failure(:authorization_unavailable)
  end

  defp disclose_provider_result(result, _authorize, _server), do: result

  defp current_provider_reply?(server, token) do
    GenServer.call(server, {:current_provider_reply?, token}, 500)
  catch
    :exit, _ -> false
  end

  @doc "Dispatches a reserved BO binding without accepting a caller-supplied target or arguments."
  def ui_provider_execute(actor, owner, instance, token, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + @provider_call_timeout

    GenServer.call(
      runtime(opts),
      {:ui_provider_execute, actor, owner, instance, token, deadline},
      @provider_call_timeout + 1_000
    )
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> {:error, :outcome_unknown}
  end

  @doc "The PubSub topic for catalog availability changes; notifications carry no catalog data."
  def ui_catalog_topic, do: @ui_catalog_topic

  @doc "Notifies UI hosts that bound views must be refreshed."
  def ui_bindings_topic, do: @ui_bindings_topic

  @doc "Updates ephemeral view state for the authorized Engine adapter."
  def ui_scope(operation, opts \\ []) do
    GenServer.call(runtime(opts), {:ui_scope, operation}, 1_000)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Exchanges a typed UI request for the authorized Engine caller.

  Callers supply the context of their validated operation and recheck authorization
  and context before publishing UI or a mutation receipt.
  """
  def ui_exchange(context, kind, message, opts \\ []) do
    if timeout = Exchange.timeout_ms(kind, message) do
      deadline = System.monotonic_time(:millisecond) + timeout
      scope = Keyword.get(opts, :reply_scope, [])

      GenServer.call(
        runtime(opts),
        {:ui_exchange, context, kind, message, deadline, scope},
        timeout + 1_000
      )
    else
      {:error, :invalid_argument}
    end
  catch
    :exit, {:noproc, _} -> {:error, :unavailable}
    :exit, _ -> Exchange.lost_result(kind, :unavailable)
  end

  defp runtime(opts) do
    Keyword.get_lazy(opts, :server, fn ->
      Zaq.Config.get(:zaq, :extension_runtime, __MODULE__, opts)
    end)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {health, configured?} =
      case Client.settings(opts) do
        {:ok, _} -> {%Health{status: :checking}, true}
        {:error, :unconfigured} -> {%Health{status: :unconfigured}, false}
        {:error, reason} -> {%Health{status: :error, reason: reason}, false}
      end

    poll_interval = Keyword.get(opts, :poll_interval_ms, 30_000)
    retry_interval = Keyword.get(opts, :reconnect_interval_ms, min(poll_interval, 1_000))

    state = %{
      health: health,
      checked_monotonic: nil,
      reader: nil,
      writer: nil,
      writing: false,
      enrollment: nil,
      enrollment_supported: false,
      enrollment_features: [],
      ui: %Exchange{},
      ui_catalog: CatalogCache.new(opts[:ui_catalog]),
      ui_scopes: %{},
      provider: %ProviderExchange{},
      provider_publication: nil,
      catalog_sync: nil,
      provider_permission_check: nil,
      actions:
        ActionSession.new(Keyword.get(opts, :action_supervisor, __MODULE__.ActionSupervisor)),
      probe_due: false,
      cleanup: nil,
      connection_name: nil,
      generation: nil,
      hello_offer: nil,
      pending: nil,
      first_probe: true,
      started_at_us: nil,
      deadline: nil,
      scheduled: nil,
      phase: :disconnected,
      role: :active,
      managed: nil,
      control: nil,
      alternate: nil,
      rotation: nil,
      max_envelope_bytes: Protocol.max_envelope_bytes(),
      opts: opts,
      poll_interval_ms: poll_interval,
      probe_timeout_ms: Keyword.get(opts, :probe_timeout_ms, 5_000),
      stale_after_ms: Keyword.get(opts, :stale_after_ms, 45_000),
      retry_interval_ms: retry_interval,
      retry_delay_ms: retry_interval,
      clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
      response_clock:
        Keyword.get(opts, :response_clock, fn -> System.monotonic_time(:microsecond) end)
    }

    if configured?, do: send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    health =
      if state.checked_monotonic &&
           state.clock.() - state.checked_monotonic > state.stale_after_ms do
        %{
          state.health
          | status: :unreachable,
            reason: :stale,
            response_time_us: nil,
            software_version: nil
        }
      else
        state.health
      end

    {:reply, health, state}
  end

  def handle_call({:enrollment, deadline, request}, from, state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      state.phase != :ready or state.role != :active or remaining <= 0 ->
        {:reply, {:error, :unavailable}, state}

      not enrollment_allowed?(request, state) ->
        {:reply, {:error, :unsupported}, state}

      control_busy?(state, :enrollment) ->
        {:reply, {:error, :busy}, state}

      true ->
        dispatch_enrollment(request, from, remaining, state)
    end
  end

  def handle_call(:ui_catalog, _from, state), do: {:reply, catalog_for(state), state}

  def handle_call(:provider_catalog, _from, state) do
    {:reply, active_provider_entries(state), state}
  end

  def handle_call(:provider_permission_snapshot, _from, state) do
    {:reply, live_permission_snapshot(state), state}
  end

  def handle_call({:current_provider_reply?, token}, _from, state) do
    current? =
      state.phase == :ready and state.role == :active and is_nil(state.catalog_sync) and
        token == {state.generation, state.provider.catalog.revision}

    {:reply, current?, state}
  end

  def handle_call({:provider_origin, generation}, _from, %{generation: generation} = state),
    do: {:reply, active_provider_entries(state), state}

  def handle_call({:provider_origin, _generation}, _from, state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call(
        {:provider_execute, target, params, context, mode, deadline},
        from,
        %{phase: :ready, role: :active, provider: %{catalog: %{revision: revision}}} = state
      )
      when revision > 0 do
    request = {target, params, context, mode, deadline}

    case ProviderExchange.enqueue(state.provider, request, from) do
      {:ok, provider} -> {:noreply, pump_actions(%{state | provider: provider})}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:provider_execute, _target, _params, _context, _mode, _deadline}, _from, state) do
    {:reply, {:error, :unavailable}, state}
  end

  def handle_call({:ui_provider_execute, actor, owner, instance, token, deadline}, from, state) do
    with {:ok, target, args} <- bound_action(state, actor, owner, instance, token),
         {:ok, context} <- project_bo_context(owner),
         target <- Map.put(target, :ui_authorization, {actor, owner, instance, token}),
         request <- {target, args, context, :SYNC, deadline},
         {:ok, provider} <- ProviderExchange.enqueue(state.provider, request, from),
         {:ok, scopes} <- Scopes.claim_provider(state.ui_scopes, instance, token) do
      {:noreply, pump_actions(%{state | provider: provider, ui_scopes: scopes})}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:ui_scope, operation}, {caller, _tag}, state) do
    {result, scopes} = update_ui_scope(state, caller, operation)
    {:reply, result, %{state | ui_scopes: scopes}}
  end

  def handle_call({:ui_exchange, context, kind, message, deadline, scope}, from, state) do
    with {:ok, current} <- ui_context_for(state),
         :ok <- check_ui_admission(state, from, context, current),
         {:ok, frame, ui} <-
           Exchange.dispatch(state.ui, state.generation, kind, message, deadline, from, scope) do
      send(state.writer.pid, {:write, frame})
      {:noreply, %{state | ui: ui, writing: true}}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:extension_frame, generation, frame, _received_at} = message, _from, state) do
    case stream_location(state, generation) do
      nil ->
        {:reply, {:reject, :invalid_envelope}, state}

      location ->
        if control_frame?(frame) and stream(state, location).phase == :ready do
          handle_handover(frame, location, state)
        else
          {:reply, reply, next} = stream_call(message, stream_with_usage(state, location))
          next = state |> put_stream(location, next) |> advance_handover()
          {:reply, reply, notify_catalog_change(state, next)}
        end
    end
  end

  def handle_call({:provider_frame, generation, frame, received_at, bytes}, _from, state) do
    case stream_location(state, generation) do
      nil ->
        {:reply, {:reject, :invalid_envelope}, state}

      location ->
        stream = stream(state, location)
        {:reply, reply, next} = receive_provider_frame(frame, received_at, bytes, stream)
        next = state |> put_stream(location, next) |> advance_handover()
        {:reply, reply, notify_catalog_change(state, next)}
    end
  end

  def handle_call(
        {:oversized_extension_frame, generation} = message,
        _from,
        state
      ) do
    case stream_location(state, generation) do
      nil ->
        {:reply, {:reject, :resource_exhausted}, state}

      location ->
        {:reply, reply, next} = stream_call(message, stream(state, location))
        {:reply, reply, notify_catalog_change(state, put_stream(state, location, next))}
    end
  end

  @impl true
  def format_status(%{state: state} = status) do
    status
    |> Map.replace!(
      :state,
      Map.put(stream_status(state), :alternate, stream_status(state.alternate))
    )
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  defp stream_status(nil), do: nil

  defp stream_status(stream) do
    %{
      phase: stream.phase,
      role: stream.role,
      health: stream.health.status,
      enrollment_in_flight: not is_nil(stream.enrollment),
      pending_actions: map_size(stream.actions.requests),
      queued_replies:
        Enum.count(stream.actions.replies, fn {_sequence, reply} -> reply.frame != nil end)
    }
  end

  defp ui_context_for(%{phase: :ready, role: :active, generation: generation, ui: ui}) do
    if ui.limit, do: {:ok, {generation, ui.revision}}, else: {:error, :unsupported}
  end

  defp ui_context_for(_state), do: {:error, :unavailable}

  defp catalog_for(state) do
    with {:ok, context} <- ui_context_for(state),
         {:ok, catalog} <- state.ui_catalog.result do
      {:ok, context, catalog}
    end
  end

  defp update_ui_scope(state, _caller, {:open, owner, scope, view}) do
    with {:ok, context, _catalog} when context == scope.context <- catalog_for(state),
         true <- live_bindings?(state, view.action_bindings) do
      Scopes.open(state.ui_scopes, owner, scope, view)
    else
      _ -> {{:error, :stale}, state.ui_scopes}
    end
  end

  defp update_ui_scope(state, _caller, {:provider_snapshot, context}),
    do: {provider_snapshot(state, context), state.ui_scopes}

  defp update_ui_scope(state, caller, {:reserve_table, owner, instance, table, page}) do
    case catalog_for(state) do
      {:ok, _, _} -> Scopes.reserve_table(state.ui_scopes, owner, instance, table, page, caller)
      {:error, _} = error -> {error, state.ui_scopes}
    end
  end

  defp update_ui_scope(state, caller, {:reserve, owner, instance, gesture, submission}) do
    case catalog_for(state) do
      {:ok, _context, _catalog} ->
        Scopes.reserve(state.ui_scopes, owner, instance, gesture, submission, caller)

      {:error, _} = error ->
        {error, state.ui_scopes}
    end
  end

  defp update_ui_scope(state, _caller, {:recovery_render, owner, instance, token}) do
    Scopes.recovery_render(state.ui_scopes, owner, instance, token)
  end

  defp update_ui_scope(state, _caller, {:complete, owner, instance, token, result}) do
    case catalog_for(state) do
      {:ok, _context, catalog} ->
        snapshot = if state.ui.bindings?, do: state.provider.catalog
        Scopes.complete(state.ui_scopes, owner, instance, token, result, catalog, snapshot)

      {:error, _} ->
        {Scopes.discard_effect(result), state.ui_scopes}
    end
  end

  defp update_ui_scope(
         state,
         caller,
         {:complete_provider, actor, owner, instance, token, result}
       ) do
    case {bound_action(state, actor, owner, instance, token), result} do
      {{:ok, _, _}, {:recovered, reply}} ->
        update_ui_scope(state, caller, {:complete, owner, instance, token, reply})

      {{:ok, _, _}, _} ->
        Scopes.complete_provider(state.ui_scopes, owner, instance, token, result)

      {{:error, _} = error, _} ->
        reply =
          if uncertain_provider_result?(result) and Access.authorized?(actor, owner),
            do: {:error, :outcome_unknown},
            else: error

        {reply, Scopes.close(state.ui_scopes, owner, instance)}
    end
  end

  defp update_ui_scope(state, _caller, {:close, owner, instance}),
    do: {:ok, Scopes.close(state.ui_scopes, owner, instance)}

  defp update_ui_scope(state, _caller, {:take_drawer, owner, parent, token}),
    do: Scopes.take_drawer(state.ui_scopes, owner, parent, token)

  defp update_ui_scope(state, _caller, {:cancel_confirmation, owner, instance, token}),
    do: {:ok, Scopes.cancel_confirmation(state.ui_scopes, owner, instance, token)}

  defp update_ui_scope(state, _caller, {:revoke, owner}),
    do: {:ok, Scopes.revoke(state.ui_scopes, owner)}

  defp update_ui_scope(state, _caller, _operation),
    do: {{:error, :invalid_argument}, state.ui_scopes}

  defp uncertain_provider_result?({:error, %ProviderFailure{effects_may_have_occurred: true}}),
    do: true

  defp uncertain_provider_result?(result), do: result == {:error, :outcome_unknown}

  defp provider_snapshot(state, context) do
    with {:ok, ^context} <- ui_context_for(state),
         %{ui: %{bindings?: true}, provider: %{catalog: catalog}} <- state,
         true <- catalog.revision > 0 do
      {:ok, catalog}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp active_provider_entries(%{
         phase: :ready,
         role: :active,
         catalog_sync: %{latest: %{entries: entries}}
       })
       when map_size(entries) == 0,
       do: {:ok, %{}}

  defp active_provider_entries(%{
         phase: :ready,
         role: :active,
         catalog_sync: nil,
         provider: %{catalog: %{revision: revision, entries: entries}}
       })
       when revision > 0,
       do: {:ok, entries}

  defp active_provider_entries(_state), do: {:error, :unavailable}

  defp live_permission_snapshot(%{
         phase: :ready,
         role: :active,
         catalog_sync: nil,
         provider_publication: publication,
         provider: %{catalog: %{authoritative?: true} = catalog}
       }) do
    {:ok, %{entries: catalog.entries, permissions: catalog.permissions, publication: publication}}
  end

  defp live_permission_snapshot(_state), do: {:error, :unavailable}

  defp live_bindings?(_state, nil), do: true

  defp live_bindings?(state, %{revision: revision}),
    do: state.ui.bindings? and state.provider.catalog.revision == revision

  defp bound_action(state, actor, owner, instance, token) do
    with true <- Access.authorized?(actor, owner),
         {:ok, context} <- ui_context_for(state),
         {:ok, target, args} <-
           Scopes.provider_request(state.ui_scopes, owner, instance, token, context),
         true <- live_bindings?(state, %{revision: target.catalog_revision}) do
      {:ok, target, args}
    else
      _ -> {:error, :stale}
    end
  end

  defp project_bo_context({user_id, _session, _nonce}) do
    actor = %{kind: :bo_user, user_id: user_id, subject: Integer.to_string(user_id)}
    ExternalActionContext.project(actor, :back_office, %{}, %{})
  end

  defp notify_catalog_change(previous, next) do
    case {catalog_for(previous), catalog_for(next)} do
      {same, same} -> :ok
      {{:ok, _, _}, _} -> broadcast_catalog_change()
      {_, {:ok, _, _}} -> broadcast_catalog_change()
      _ -> :ok
    end

    if permission_catalog_state(previous) != permission_catalog_state(next) do
      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        ExternalPermission.changes_topic(),
        :gateway_permissions_changed
      )
    end

    next
  end

  defp permission_catalog_state(%{catalog_sync: %ProviderCatalogSync{}}), do: :reconciling

  defp permission_catalog_state(state) do
    case live_permission_snapshot(state) do
      {:ok, %{permissions: definitions}} -> {:live, definitions}
      _ -> :unavailable
    end
  end

  defp broadcast_catalog_change do
    Phoenix.PubSub.broadcast(
      Zaq.PubSub,
      @ui_catalog_topic,
      {:extension_ui_catalog_changed, self()}
    )
  end

  defp check_ui_admission(_state, _from, context, current) when context != current,
    do: {:error, :stale}

  defp check_ui_admission(state, from, _context, _current) do
    if state.writing or Exchange.busy?(state.ui, from), do: {:error, :busy}, else: :ok
  end

  defp enrollment_allowed?(request, state) do
    state.enrollment_supported and
      Enrollment.allowed?(request, state.enrollment_features)
  end

  defp control_busy?(state, control) do
    state.writing or not is_nil(state[control]) or
      match?(%{^control => %{}}, state.alternate)
  end

  defp dispatch_enrollment(request, from, remaining, state) do
    id = Ecto.UUID.generate()
    frame = Protocol.enrollment_request(id, request)

    timeout =
      min(remaining, Keyword.get(state.opts, :enrollment_timeout_ms, @enrollment_timeout_ms))

    {kind, payload} = request.operation
    operation = {kind, %{operation_id: Map.get(payload, :operation_id)}}
    dispatch_control(:enrollment, frame, from, timeout, operation, state)
  end

  defp dispatch_control(control, frame, from, timeout, operation, state) do
    if IO.iodata_length(Protobuf.encode_to_iodata(frame)) <= state.max_envelope_bytes do
      id = frame.request_id

      timer =
        Process.send_after(self(), {:control_deadline, state.generation, {control, id}}, timeout)

      send(state.writer.pid, {:write, frame})

      pending = %{
        id: id,
        from: from,
        timer: timer,
        operation: operation,
        deadline: System.monotonic_time(:millisecond) + timeout
      }

      {:noreply, state |> Map.put(control, pending) |> Map.put(:writing, true)}
    else
      {:reply, {:error, :invalid_argument}, state}
    end
  end

  defp stream_call(
         {:extension_frame, _generation, frame, _received_at},
         %{phase: :negotiating} = state
       ) do
    with {:ok, limit} <- Protocol.negotiate_offer(frame, state.hello_offer),
         {:hello, hello} <- frame.payload,
         {:ok, managed} <- Protocol.managed(hello, Keyword.get(state.opts, :replacement)),
         {:ok, action_limits} <- ActionProtocol.negotiate(hello, limit),
         {:ok, provider_limits} <- Protocol.provider_limits(hello, action_limits) do
      send(self(), {:probe, state.generation})
      enrollment_supported = Protocol.enrollment?(hello)
      enrollment_features = Protocol.enrollment_features(hello, action_limits, limit)

      actions =
        ActionSession.configure(
          state.actions,
          action_limits,
          state.generation,
          Protocol.execution_timeout?(hello)
        )

      {:reply, {:continue, limit},
       %{
         state
         | phase: :ready,
           max_envelope_bytes: limit,
           actions: actions,
           provider: %ProviderExchange{limits: provider_limits},
           managed: managed,
           enrollment_supported: enrollment_supported,
           enrollment_features: enrollment_features,
           ui: %Exchange{
             limit: Protocol.ui_limit(hello, limit),
             bindings?: Protocol.ui_action_bindings?(hello)
           }
       }}
    else
      {:error, reason} ->
        reject_frame(state, reason)
    end
  end

  defp stream_call(
         {:extension_frame, _generation, frame, received_at},
         %{phase: :ready} = state
       ) do
    case Protocol.validate(frame) do
      :ok -> receive_frame(frame, received_at, state)
      {:error, reason} -> reject_frame(state, reason)
    end
  end

  defp stream_call({:extension_frame, _generation, _frame, _received_at}, state),
    do: {:reply, {:reject, :invalid_envelope}, state}

  defp stream_call(
         {:oversized_extension_frame, generation},
         %{generation: generation} = state
       )
       when not is_nil(generation),
       do: reject_frame(state, :resource_exhausted)

  defp stream_call({:oversized_extension_frame, _generation}, state),
    do: {:reply, {:reject, :resource_exhausted}, state}

  @impl true
  def handle_info({:handover_retry, token}, %{rotation: %{token: token, stage: :retry}} = state) do
    {:noreply, start_candidate(state)}
  end

  def handle_info({:handover_deadline, token}, %{rotation: %{token: token}} = state) do
    {:noreply, notify_catalog_change(state, deadline_handover(state))}
  end

  def handle_info({{:ui_catalog_result, context}, result}, state) do
    current =
      case ui_context_for(state) do
        {:ok, active} -> active
        {:error, _} -> nil
      end

    cache = CatalogCache.install(state.ui_catalog, context, current, result)
    next = pump_actions(%{state | ui_catalog: cache})
    {:noreply, notify_catalog_change(state, next)}
  end

  def handle_info(message, state) do
    case event_stream(state, message) do
      nil ->
        {:noreply, state}

      location ->
        event =
          case message do
            {:probe, _generation} -> :probe
            other -> other
          end

        {:noreply, next} = stream_info(event, stream(state, location))
        next = state |> put_stream(location, next) |> advance_handover()
        {:noreply, notify_catalog_change(state, next)}
    end
  end

  defp open_stream(state) do
    owner = self()
    generation = make_ref()
    name = make_ref()
    opts = Keyword.put(state.opts, :connection_name, name)
    action_bindings? = Keyword.get(opts, :ui_action_bindings, not is_nil(opts[:ui_catalog]))

    hello =
      Protocol.hello(Ecto.UUID.generate(), opts[:replacement], true, action_bindings? == true)

    started_at_us = state.response_clock.()

    writer =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        send(
          owner,
          {:provider_publication, generation, ProviderContracts.publication_generation()}
        )

        Writer.run(owner, generation, hello, opts)
      end)

    state = %{
      state
      | writer: writer,
        generation: generation,
        connection_name: name,
        hello_offer: hello,
        started_at_us: started_at_us,
        first_probe: true,
        scheduled: nil,
        max_envelope_bytes: Protocol.max_envelope_bytes(),
        phase: :connecting
    }

    start_deadline(state)
  end

  defp stream_info(:connect, %{phase: :disconnected} = state) do
    if match?(%{stage: :failed}, Map.get(state, :rotation)) and Map.get(state, :alternate) do
      {:noreply, schedule_reconnect(state)}
    else
      {:noreply, open_stream(state)}
    end
  end

  defp stream_info(
         {:provider_publication, generation, publication},
         %{generation: generation} = state
       ),
       do: {:noreply, %{state | provider_publication: publication}}

  defp stream_info({:extension_stream, generation, stream}, %{generation: generation} = state) do
    owner = self()
    limit = state.max_envelope_bytes

    reader =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        Reader.run(owner, generation, stream, limit)
      end)

    {:noreply, %{state | reader: reader, phase: :negotiating}}
  end

  defp stream_info(:probe, %{phase: :ready, pending: nil, writing: false} = state) do
    {:noreply, start_probe(state)}
  end

  defp stream_info(:probe, %{phase: :ready, pending: nil, writing: true} = state) do
    state = %{state | probe_due: true, scheduled: nil}
    {:noreply, if(state.deadline, do: state, else: start_deadline(state))}
  end

  defp stream_info(:probe, %{phase: :ready} = state) do
    {:noreply, disconnect(state, :timeout)}
  end

  defp stream_info({:deadline, token}, %{deadline: {_timer, token}} = state),
    do: {:noreply, disconnect(state, :timeout)}

  defp stream_info({ref, {:error, reason}}, %{reader: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, disconnect(%{state | reader: nil}, reason)}
  end

  defp stream_info({:extension_sent, generation}, %{generation: generation} = state),
    do: {:noreply, pump_actions(%{state | writing: false})}

  defp stream_info({:extension_action_completed, generation, id, outcome}, state) do
    actions = ActionSession.complete(state.actions, generation, id, outcome)
    {:noreply, pump_actions(%{state | actions: actions})}
  end

  defp stream_info({:action_deadline, generation, id}, state) do
    actions = ActionSession.deadline(state.actions, generation, id)
    {:noreply, pump_actions(%{state | actions: actions})}
  end

  defp stream_info({:control_deadline, _generation, {control, id}}, state) do
    case state do
      %{^control => %{id: ^id}} -> {:noreply, lose_control(state, control)}
      _ -> {:noreply, state}
    end
  end

  defp stream_info({:ui_deadline, _generation, id}, state),
    do: {:noreply, pump_actions(%{state | ui: Exchange.expire(state.ui, id, :timeout)})}

  defp stream_info({:provider_deadline, generation, id}, state) do
    if Map.has_key?(state.provider.pending, id) do
      Process.send_after(
        self(),
        {:provider_drain_deadline, generation, id},
        state.provider.limits.receipt_timeout_ms
      )
    end

    {:noreply, %{state | provider: ProviderExchange.expire(state.provider, id)}}
  end

  defp stream_info({:provider_drain_deadline, _generation, id}, state) do
    if Map.has_key?(state.provider.pending, id),
      do: {:noreply, disconnect(state, :timeout)},
      else: {:noreply, state}
  end

  defp stream_info(
         {:action_receipt_deadline, generation, sequence},
         %{generation: generation} = state
       ) do
    if Map.has_key?(state.actions.replies, sequence),
      do: {:noreply, disconnect(state, :timeout)},
      else: {:noreply, state}
  end

  defp stream_info({ref, result}, %{writer: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    reason =
      case result do
        {:error, reason} -> reason
        :ok -> :unreachable
      end

    {:noreply, disconnect(%{state | writer: nil}, reason)}
  end

  defp stream_info({ref, _result}, %{cleanup: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, schedule_reconnect(%{state | cleanup: nil})}
  end

  defp stream_info(
         {ref, {id, catalog, result}},
         %{catalog_sync: %{task: %Task{ref: ref}}} = state
       ) do
    Process.demonitor(ref, [:flush])

    case result do
      :ok ->
        sync = ProviderCatalogSync.complete(state.catalog_sync, state.provider_publication)
        provider = %{state.provider | catalog: catalog}

        {:noreply,
         state |> Map.put(:catalog_sync, sync) |> install_provider(provider) |> pump_actions()}

      {:error, reason} ->
        {:noreply, reject_catalog(%{state | catalog_sync: nil}, id, reason)}
    end
  end

  defp stream_info({ref, {token, result}}, %{provider_permission_check: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_provider_permission_check(state, {token, result})}
  end

  defp stream_info({:DOWN, ref, :process, _pid, _reason}, %{reader: %Task{ref: ref}} = state),
    do: {:noreply, disconnect(%{state | reader: nil}, :unreachable)}

  defp stream_info({:DOWN, ref, :process, _pid, _reason}, %{writer: %Task{ref: ref}} = state),
    do: {:noreply, disconnect(%{state | writer: nil}, :unreachable)}

  defp stream_info({:DOWN, ref, :process, _pid, _reason}, %{cleanup: %Task{ref: ref}} = state),
    do: {:noreply, schedule_reconnect(%{state | cleanup: nil})}

  defp stream_info(
         {:DOWN, ref, :process, _pid, _reason},
         %{catalog_sync: %{task: %Task{ref: ref}}} = state
       ),
       do: {:noreply, reject_catalog(%{state | catalog_sync: nil}, "", :resource_exhausted)}

  defp stream_info(
         {:DOWN, ref, :process, _pid, _reason},
         %{provider_permission_check: %Task{ref: ref}} = state
       ),
       do:
         {:noreply,
          reject_catalog(%{state | provider_permission_check: nil}, "", :resource_exhausted)}

  defp stream_info({:DOWN, ref, :process, _pid, _reason}, %{actions: %{workers: workers}} = state)
       when is_map_key(workers, ref) do
    actions = ActionSession.worker_down(state.actions, ref)
    {:noreply, pump_actions(%{state | actions: actions})}
  end

  defp stream_info({:DOWN, ref, :process, _pid, _reason}, state),
    do:
      {:noreply,
       pump_actions(%{
         state
         | ui: Exchange.caller_down(state.ui, ref),
           ui_scopes: Scopes.caller_down(state.ui_scopes, ref)
       })}

  defp stream_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if match?({:ok, _, _}, catalog_for(state)), do: broadcast_catalog_change()

    if permission_catalog_state(state) != :unavailable do
      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        ExternalPermission.changes_topic(),
        :gateway_permissions_changed
      )
    end

    if state.alternate, do: stop_stream(state.alternate)
    stop_stream(state)
  end

  defp stop_stream(state) do
    ProviderCatalogSync.cancel(state.catalog_sync)
    stop_task(state.provider_permission_check)
    stop_task(state.reader)
    stop_writer(state.writer)
    stop_task(state.cleanup)
    if state.connection_name, do: Client.disconnect(state.connection_name)
    :ok
  end

  defp stream_location(_state, nil), do: nil
  defp stream_location(%{generation: generation}, generation), do: :active
  defp stream_location(%{alternate: %{generation: generation}}, generation), do: :alternate
  defp stream_location(_state, _generation), do: nil

  defp stream(state, :active), do: state
  defp stream(state, :alternate), do: state.alternate

  defp put_stream(_state, :active, updated), do: updated
  defp put_stream(state, :alternate, updated), do: %{state | alternate: updated}

  defp stream_with_usage(state, location) do
    {current, other} =
      case location do
        :active -> {state, Map.get(state, :alternate)}
        :alternate -> {state.alternate, state}
      end

    %{current | actions: ActionSession.share_usage(current.actions, other && other.actions)}
  end

  defp event_stream(state, {kind, generation, _})
       when kind in [
              :extension_stream,
              :provider_publication,
              :action_deadline,
              :action_receipt_deadline,
              :control_deadline,
              :ui_deadline,
              :provider_deadline,
              :provider_drain_deadline
            ],
       do: stream_location(state, generation)

  defp event_stream(state, {kind, generation}) when kind in [:extension_sent, :probe],
    do: stream_location(state, generation)

  defp event_stream(state, {:extension_action_completed, generation, _id, _outcome}),
    do: stream_location(state, generation)

  defp event_stream(state, {:deadline, token}) do
    case Map.get(state, :alternate) do
      %{deadline: {_timer, ^token}} -> :alternate
      _ -> :active
    end
  end

  defp event_stream(state, {:DOWN, ref, :process, _pid, _reason}), do: ref_stream(state, ref)
  defp event_stream(state, {ref, _reply}) when is_reference(ref), do: ref_stream(state, ref)
  defp event_stream(_state, _message), do: :active

  defp ref_stream(state, ref) do
    alternate = Map.get(state, :alternate)

    if alternate &&
         (Enum.any?(
            [
              alternate.reader,
              alternate.writer,
              alternate.cleanup,
              alternate.provider_permission_check
            ],
            &match?(%Task{ref: ^ref}, &1)
          ) or
            match?(%{task: %Task{ref: ^ref}}, alternate.catalog_sync) or
            Map.has_key?(alternate.actions.workers, ref) or
            Exchange.monitors?(alternate.ui, ref)) do
      :alternate
    else
      :active
    end
  end

  defp control_frame?(%GatewayEnvelope{payload: {kind, _}}),
    do: kind in [:tls_rotation, :handover_commit, :handover_drained, :handover_close]

  defp control_frame?(_), do: false

  defp handle_handover(frame, location, state) do
    with :ok <- Protocol.validate(frame),
         true <- IO.iodata_length(Protobuf.encode_to_iodata(frame)) <= 512,
         {:ok, next} <- handover_control(frame.payload, location, state) do
      {:reply, :continue, notify_catalog_change(state, advance_handover(next))}
    else
      _ ->
        {:reply, reply, next} = reject_frame(stream(state, location), :invalid_envelope)
        {:reply, reply, notify_catalog_change(state, put_stream(state, location, next))}
    end
  end

  defp handover_control({:tls_rotation, %{credential_generation: generation}}, :active, state) do
    cond do
      not Credentials.valid_id?(generation) ->
        :error

      generation == state.managed.credential_generation ->
        {:ok, state}

      state.rotation != nil ->
        {:ok, state}

      true ->
        rotation = %{
          stage: :candidate,
          generation: generation,
          delay: state.retry_interval_ms,
          pair: nil,
          timer: nil,
          token: nil
        }

        {:ok, start_candidate(%{state | rotation: rotation})}
    end
  end

  defp handover_control(
         {:handover_commit, pair},
         :active,
         %{rotation: %{stage: :await_commit, pair: pair}, alternate: %{phase: :ready} = candidate} =
           state
       ) do
    old =
      state
      |> Map.drop([:alternate, :rotation])
      |> Map.merge(%{
        role: :draining,
        ui_catalog: CatalogCache.reset(state.ui_catalog),
        ui_scopes: Scopes.clear(state.ui_scopes)
      })
      |> retire_provider()

    next =
      candidate
      |> Map.merge(%{alternate: old, rotation: state.rotation, role: :active, opts: state.opts})
      |> queue_control(:handover_cutover_ack, pair)
      |> handover_timer(:draining, @drain_ms)

    {:ok, next}
  end

  defp handover_control(
         {:handover_drained, pair},
         :alternate,
         %{rotation: %{stage: :draining, pair: pair}} = state
       ),
       do: {:ok, put_stage(state, :wait_local_drain)}

  defp handover_control(
         {:handover_close, pair},
         :alternate,
         %{rotation: %{stage: :await_close, pair: pair}} = state
       ) do
    {:ok,
     state
     |> put_stream(:alternate, queue_control(state.alternate, :handover_close_ack, pair))
     |> put_stage(:closing)}
  end

  defp handover_control(
         {kind, pair},
         :alternate,
         %{rotation: %{stage: stage, pair: pair}} = state
       )
       when (kind == :handover_commit and
               stage in [:draining, :wait_local_drain, :await_close, :closing]) or
              (kind == :handover_drained and stage in [:wait_local_drain, :await_close, :closing]) or
              (kind == :handover_close and stage == :closing),
       do: {:ok, state}

  defp handover_control(_payload, _location, _state), do: :error

  defp start_candidate(state) do
    replacement = %ReplacementHello{
      predecessor_stream_id: state.managed.stream_id,
      credential_generation: state.rotation.generation
    }

    candidate =
      state
      |> Map.drop([:rotation, :alternate])
      |> Map.merge(%{
        opts: Keyword.put(state.opts, :replacement, replacement),
        actions: ActionSession.new(state.actions.action_supervisor),
        provider: %ProviderExchange{},
        catalog_sync: nil,
        provider_permission_check: nil,
        provider_publication: nil,
        role: :candidate,
        phase: :disconnected,
        health: %Health{status: :checking},
        reader: nil,
        writer: nil,
        cleanup: nil,
        writing: false,
        enrollment: nil,
        enrollment_supported: false,
        enrollment_features: [],
        ui: %Exchange{},
        ui_catalog: CatalogCache.reset(state.ui_catalog),
        ui_scopes: %{},
        control: nil,
        probe_due: false,
        pending: nil,
        deadline: nil,
        scheduled: nil,
        managed: nil
      })
      |> open_stream()

    %{state | alternate: candidate}
    |> handover_timer(:candidate, @handover_setup_ms)
  end

  defp queue_control(state, kind, pair) do
    pump_actions(%{state | control: Protocol.handover(kind, pair)})
  end

  defp put_stage(state, stage), do: %{state | rotation: %{state.rotation | stage: stage}}

  defp handover_timer(state, stage, timeout) do
    if state.rotation.timer, do: Process.cancel_timer(state.rotation.timer)
    token = make_ref()
    message = if stage == :retry, do: :handover_retry, else: :handover_deadline
    timer = Process.send_after(self(), {message, token}, timeout)
    %{state | rotation: %{state.rotation | stage: stage, timer: timer, token: token}}
  end

  defp advance_handover(%{rotation: nil} = state), do: state

  defp advance_handover(
         %{
           rotation: %{stage: :candidate},
           alternate: %{health: %{status: :healthy}} = candidate,
           phase: :ready
         } = state
       ) do
    pair = %HandoverPair{
      predecessor_stream_id: state.managed.stream_id,
      successor_stream_id: candidate.managed.stream_id,
      credential_generation: state.rotation.generation
    }

    %{state | rotation: %{state.rotation | pair: pair}}
    |> queue_control(:handover_ready, pair)
    |> handover_timer(:await_commit, @handover_setup_ms)
  end

  defp advance_handover(
         %{rotation: %{stage: :candidate} = rotation, alternate: %{phase: :closed}, phase: :ready} =
           state
       ) do
    %{state | alternate: nil, rotation: %{rotation | delay: min(rotation.delay * 2, 30_000)}}
    |> handover_timer(:retry, rotation.delay)
  end

  defp advance_handover(%{rotation: %{stage: :candidate}, phase: phase} = state)
       when phase in [:cleanup, :disconnected],
       do: fail_closed(state)

  defp advance_handover(%{rotation: %{stage: :retry}, phase: phase} = state)
       when phase != :ready,
       do: clear_handover(state)

  defp advance_handover(%{rotation: %{stage: :await_commit}, alternate: %{phase: phase}} = state)
       when phase in [:cleanup, :closed],
       do: fail_closed(state)

  defp advance_handover(%{rotation: %{stage: stage}, phase: phase} = state)
       when stage in [:await_commit, :draining, :wait_local_drain, :await_close, :closing] and
              phase in [:cleanup, :disconnected],
       do: fail_closed(state)

  defp advance_handover(
         %{rotation: %{stage: :wait_local_drain, pair: pair}, alternate: old} = state
       ) do
    if settled?(old) do
      state
      |> put_stream(:alternate, queue_control(old, :handover_drained, pair))
      |> put_stage(:await_close)
    else
      state
    end
  end

  defp advance_handover(%{rotation: %{stage: stage}, alternate: %{phase: :closed}} = state)
       when stage in [:draining, :wait_local_drain, :await_close, :closing],
       do: clear_handover(state)

  defp advance_handover(
         %{rotation: %{stage: :failed}, alternate: alternate, phase: phase} = state
       )
       when phase in [:cleanup, :disconnected] and
              (is_nil(alternate) or alternate.phase == :closed),
       do: clear_handover(state)

  defp advance_handover(%{rotation: %{stage: :failed}, alternate: alternate} = state) do
    state = close_settled(state)
    if alternate, do: %{state | alternate: close_settled(alternate)}, else: state
  end

  defp advance_handover(state), do: state

  defp settled?(%{
         phase: :ready,
         writing: false,
         control: nil,
         enrollment: nil,
         ui: %{pending: pending},
         actions: actions,
         provider: provider
       })
       when map_size(pending) == 0,
       do: ActionSession.settled?(actions) and ProviderExchange.settled?(provider)

  defp settled?(_), do: false

  defp close_settled(stream),
    do: if(settled?(stream), do: disconnect(stream, :unreachable), else: stream)

  defp fail_closed(state) do
    state =
      if state.alternate,
        do: %{
          state
          | alternate: retire_provider(%{state.alternate | role: :draining, control: nil})
        },
        else: state

    %{state | role: :fenced, control: nil}
    |> retire_provider()
    |> handover_timer(:failed, @drain_ms)
    |> advance_handover()
  end

  defp deadline_handover(%{rotation: %{stage: :candidate}, alternate: %{phase: phase}} = state)
       when phase in [:connecting, :negotiating, :ready, :rejecting],
       do: %{state | alternate: disconnect(state.alternate, :timeout)}

  defp deadline_handover(%{rotation: %{stage: :candidate}} = state), do: state
  defp deadline_handover(%{rotation: %{stage: :await_commit}} = state), do: fail_closed(state)

  defp deadline_handover(state) do
    state =
      if state.rotation.stage == :failed and state.phase == :ready,
        do: disconnect(state, :timeout),
        else: state

    case state.alternate do
      %{phase: phase} = alternate when phase in [:connecting, :negotiating, :ready, :rejecting] ->
        %{state | alternate: disconnect(alternate, :timeout)}

      _ ->
        state
    end
  end

  defp clear_handover(state) do
    if state.rotation.timer, do: Process.cancel_timer(state.rotation.timer)

    if state.alternate do
      Enum.each(Map.keys(state.alternate.actions.workers), &Process.demonitor(&1, [:flush]))
    end

    %{state | rotation: nil, alternate: nil, role: :active}
  end

  defp receive_frame(
         %GatewayEnvelope{
           request_id: id,
           payload: {:health_response, %HealthResponse{} = response}
         },
         _received_at,
         %{pending: %{id: id} = pending} = state
       ) do
    result =
      if response.status == "ok",
        do: {:ok, response.software_version},
        else: {:error, :unexpected_status}

    elapsed_us = max(state.response_clock.() - pending.started_at_us, 0)

    state =
      state
      |> cancel_deadline()
      |> put_health(result, elapsed_us)
      |> Map.merge(%{pending: nil, first_probe: false, retry_delay_ms: state.retry_interval_ms})

    timer = Process.send_after(self(), {:probe, state.generation}, state.poll_interval_ms)
    {:reply, :continue, %{state | scheduled: timer}}
  end

  defp receive_frame(
         %GatewayEnvelope{payload: {:action_request, _request}},
         _received_at,
         %{role: role} = state
       )
       when role != :active,
       do: reject_frame(state, :invalid_envelope)

  defp receive_frame(
         %GatewayEnvelope{request_id: id, payload: {:action_request, request}},
         received_at,
         state
       ) do
    case ActionSession.request(state.actions, id, request, received_at) do
      {:ok, actions} -> {:reply, :continue, pump_actions(%{state | actions: actions})}
      {:error, reason, actions} -> reject_frame(%{state | actions: actions}, reason)
    end
  end

  defp receive_frame(
         %GatewayEnvelope{request_id: id, payload: {:action_receipt, receipt}},
         _received_at,
         state
       ) do
    case ActionSession.receipt(state.actions, id, receipt.sequence) do
      {:ok, actions} -> {:reply, :continue, %{state | actions: actions}}
      {:error, reason, actions} -> reject_frame(%{state | actions: actions}, reason)
    end
  end

  defp receive_frame(%GatewayEnvelope{payload: {:health_response, _}}, _received_at, state),
    do: {:reply, :continue, state}

  defp receive_frame(
         %GatewayEnvelope{request_id: id, payload: {:enrollment_reply, reply}},
         received_at,
         %{enrollment: %{id: id, operation: operation, deadline: deadline}} = state
       ) do
    result =
      if received_at < deadline,
        do: Enrollment.reply(reply, operation, state.enrollment_features),
        else: {:error, :outcome_unknown}

    {:reply, :continue, finish_control(state, :enrollment, result)}
  end

  defp receive_frame(
         %GatewayEnvelope{payload: {:enrollment_reply, _}},
         _received_at,
         %{enrollment_supported: true} = state
       ),
       do: {:reply, :continue, state}

  defp receive_frame(
         %GatewayEnvelope{request_id: id, payload: {:ui_reply, reply}},
         received_at,
         %{ui: %{limit: limit} = ui} = state
       )
       when not is_nil(limit) do
    ui = Exchange.receive_reply(ui, id, reply, received_at, state.role == :active)
    {:reply, :continue, pump_actions(%{state | ui: ui})}
  end

  defp receive_frame(
         %GatewayEnvelope{payload: {:ui_manifest_invalidated, invalidation}},
         _received_at,
         %{ui: %{limit: limit} = ui} = state
       )
       when not is_nil(limit) do
    if state.role == :active do
      case Exchange.invalidate(ui, invalidation) do
        {:ok, next} ->
          cache = CatalogCache.invalidate(state.ui_catalog)
          scopes = Scopes.clear(state.ui_scopes)

          {:reply, :continue,
           pump_actions(%{state | ui: next, ui_catalog: cache, ui_scopes: scopes})}

        {:error, reason} ->
          reject_frame(state, reason)
      end
    else
      {:reply, :continue, state}
    end
  end

  defp receive_frame(%GatewayEnvelope{payload: {:error, _}}, _received_at, state),
    do: reject_frame(state, :rpc_error)

  defp receive_frame(_frame, _received_at, state), do: reject_frame(state, :unsupported_operation)

  defp receive_provider_frame(_frame, _received_at, _bytes, %{provider: %{limits: nil}} = state),
    do: reject_frame(state, :unsupported_operation)

  defp receive_provider_frame(nil, _received_at, _bytes, state),
    do: reject_frame(state, :invalid_envelope)

  defp receive_provider_frame(
         %GatewayEnvelope{payload: {:gateway_action_catalog, _}},
         _received_at,
         bytes,
         state
       )
       when bytes > 65_536,
       do: reject_frame(state, :resource_exhausted)

  defp receive_provider_frame(
         %GatewayEnvelope{payload: {:gateway_action_catalog, wire}} = frame,
         _received_at,
         _bytes,
         %{phase: :ready} = state
       ) do
    previous = if state.catalog_sync, do: state.catalog_sync.latest, else: state.provider.catalog

    with :ok <- Protocol.validate(frame),
         true <- ActionProtocol.valid_id?(frame.request_id),
         {:ok, catalog} <- ProviderCatalog.replace(previous, wire, state.ui.bindings?) do
      receive_catalog(state, frame.request_id, catalog)
    else
      {:error, reason} -> reject_frame(state, reason)
      false -> reject_frame(state, :invalid_envelope)
    end
  end

  defp receive_provider_frame(frame, received_at, bytes, %{phase: :ready} = state) do
    with :ok <- Protocol.validate(frame),
         true <- ActionProtocol.valid_id?(frame.request_id),
         {:ok, provider} <- provider_payload(state, frame, received_at, bytes) do
      {:reply, :continue, state |> install_provider(provider) |> pump_actions()}
    else
      {:error, reason} -> reject_frame(state, reason)
      false -> reject_frame(state, :invalid_envelope)
    end
  end

  defp receive_provider_frame(_frame, _received_at, _bytes, state),
    do: reject_frame(state, :invalid_envelope)

  defp install_provider(state, provider) do
    changed? = state.provider.catalog.revision != provider.catalog.revision
    state = %{state | provider: provider}
    if changed?, do: invalidate_ui_bindings(state), else: state
  end

  defp invalidate_ui_bindings(%{ui: %{bindings?: true}} = state) do
    Phoenix.PubSub.broadcast(
      Zaq.PubSub,
      @ui_bindings_topic,
      {:extension_ui_bindings_changed, self()}
    )

    %{state | ui_scopes: Scopes.invalidate_bindings(state.ui_scopes)}
  end

  defp invalidate_ui_bindings(state), do: state

  defp retire_provider(state) do
    state
    |> cancel_catalog_sync()
    |> cancel_provider_permission_check()
    |> Map.put(:provider, ProviderExchange.retire(state.provider))
    |> invalidate_ui_bindings()
  end

  defp receive_catalog(state, _id, %{authoritative?: false} = catalog) do
    state = state |> cancel_catalog_sync() |> cancel_provider_permission_check()

    {:reply, :continue,
     state |> install_provider(%{state.provider | catalog: catalog}) |> pump_actions()}
  end

  defp receive_catalog(%{role: :active} = state, id, catalog) do
    case ProviderCatalogSync.enqueue(state.catalog_sync, id, catalog, state.provider_publication) do
      {:ok, sync} -> {:reply, :continue, %{state | catalog_sync: sync}}
      {:error, reason} -> reject_frame(state, reason)
    end
  end

  defp receive_catalog(state, _id, _catalog), do: reject_frame(state, :invalid_envelope)

  defp reject_catalog(state, id, reason) do
    send(state.writer.pid, {:reject, Protocol.reject(id, reason)})
    {:reply, _, state} = reject_frame(state, reason)
    state
  end

  defp cancel_catalog_sync(state) do
    ProviderCatalogSync.cancel(state.catalog_sync)
    %{state | catalog_sync: nil}
  end

  defp provider_payload(
         %{role: role, provider: provider} = state,
         %{request_id: id, payload: {:provider_action_reply, reply}},
         received_at,
         bytes
       )
       when role in [:active, :draining, :fenced],
       do:
         ProviderExchange.receive_reply(
           provider,
           id,
           reply,
           bytes,
           received_at,
           binding_authorization(state)
         )

  defp provider_payload(_, _, _, _), do: {:error, :invalid_envelope}

  defp pump_actions(%{phase: :ready, writing: false, probe_due: true} = state) do
    start_probe(state)
  end

  defp pump_actions(%{phase: :ready, writing: false, control: frame} = state)
       when not is_nil(frame) do
    send(state.writer.pid, {:write, frame})
    %{state | control: nil, writing: true}
  end

  defp pump_actions(%{phase: :ready, writing: false} = state) do
    case ProviderExchange.take_receipt(state.provider) do
      {nil, _provider} ->
        pump_provider_calls(state)

      {frame, provider} ->
        send(state.writer.pid, {:write, frame})
        %{state | provider: provider, writing: true}
    end
  end

  defp pump_actions(state), do: state

  defp binding_authorization(state) do
    %{
      catalog_settled?: is_nil(state.catalog_sync),
      authorize_binding: fn {actor, owner, instance, token} ->
        with {:ok, _, _} <- bound_action(state, actor, owner, instance, token), do: :ok
      end
    }
  end

  defp pump_provider_calls(%{provider: %{limits: nil}} = state), do: pump_inbound_actions(state)

  defp pump_provider_calls(%{catalog_sync: sync} = state) when not is_nil(sync),
    do: pump_inbound_actions(state)

  defp pump_provider_calls(%{provider_permission_check: %Task{}} = state),
    do: pump_inbound_actions(state)

  defp pump_provider_calls(state), do: pump_provider_calls(state, nil)

  defp pump_provider_calls(state, permission_result) do
    usage =
      if state[:alternate], do: ProviderExchange.usage(state.alternate.provider), else: {0, 0, 0}

    wire =
      Map.merge(binding_authorization(state), %{
        generation: state.generation,
        limit: state.max_envelope_bytes,
        other_usage: usage,
        publication: state.provider_publication,
        permission_result: permission_result
      })

    case ProviderExchange.take_request(state.provider, wire) do
      {nil, provider} ->
        pump_inbound_actions(%{state | provider: provider})

      {{:check_permissions, token, target, keys}, provider} ->
        state
        |> Map.put(:provider, provider)
        |> start_provider_permission_check(token, target, keys)
        |> pump_inbound_actions()

      {frame, provider} ->
        send(state.writer.pid, {:write, frame})
        %{state | provider: provider, writing: true}
    end
  end

  defp start_provider_permission_check(state, token, target, keys) do
    definitions = state.provider.catalog.permissions
    publication = state.provider_publication

    task =
      Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
        {token, ProviderPermissions.check_grants(target, keys, definitions, publication)}
      end)

    %{state | provider_permission_check: task}
  end

  defp finish_provider_permission_check(
         %{writing: false, phase: :ready, role: :active, catalog_sync: nil} = state,
         permission_result
       ) do
    pump_provider_calls(%{state | provider_permission_check: nil}, permission_result)
  end

  defp finish_provider_permission_check(state, _permission_result) do
    pump_actions(%{state | provider_permission_check: nil})
  end

  defp cancel_provider_permission_check(state) do
    stop_task(state.provider_permission_check)
    %{state | provider_permission_check: nil}
  end

  defp pump_inbound_actions(state) do
    case ActionSession.take_next(state.actions) do
      {nil, _actions} ->
        pump_catalog(state)

      {{_sequence, frame}, actions} ->
        send(state.writer.pid, {:write, frame})
        %{state | actions: actions, writing: true}
    end
  end

  defp pump_catalog(%{ui_catalog: %{refresh?: true, pending: nil} = cache} = state) do
    with {:ok, {generation, _revision} = context} <- ui_context_for(state),
         # Deliver the result through the same exchange without calling our own GenServer.
         from = {self(), {:ui_catalog_result, context}},
         false <- Exchange.busy?(state.ui, from) do
      deadline = System.monotonic_time(:millisecond) + Exchange.timeout_ms(:discover, cache.offer)
      cache = %{cache | refresh?: false, pending: context}

      case Exchange.dispatch(state.ui, generation, :discover, cache.offer, deadline, from, []) do
        {:ok, frame, ui} ->
          send(state.writer.pid, {:write, frame})
          %{state | ui: ui, ui_catalog: cache, writing: true}

        {:error, _} = error ->
          %{state | ui_catalog: CatalogCache.install(cache, context, context, error)}
      end
    else
      _ -> state
    end
  end

  defp pump_catalog(state), do: state

  defp start_probe(state) do
    pending = %{
      id: Ecto.UUID.generate(),
      started_at_us: if(state.first_probe, do: state.started_at_us, else: state.response_clock.())
    }

    send(state.writer.pid, {:write, Protocol.health_request(pending.id)})

    state = %{state | pending: pending, writing: true, scheduled: nil, probe_due: false}
    if state.deadline, do: state, else: start_deadline(state)
  end

  defp reject_frame(state, reason) do
    if state.scheduled, do: Process.cancel_timer(state.scheduled)

    state =
      state
      |> cancel_catalog_sync()
      |> cancel_provider_permission_check()
      |> put_health({:error, reason})
      |> Map.merge(%{
        phase: :rejecting,
        scheduled: nil,
        provider: ProviderExchange.disconnect(state.provider)
      })

    state = if state.deadline, do: state, else: start_deadline(state)
    {:reply, {:reject, reason}, state}
  end

  defp start_deadline(state) do
    token = make_ref()
    timer = Process.send_after(self(), {:deadline, token}, state.probe_timeout_ms)
    %{state | deadline: {timer, token}}
  end

  defp cancel_deadline(state) do
    if state.deadline, do: Process.cancel_timer(elem(state.deadline, 0))
    %{state | deadline: nil}
  end

  defp disconnect(state, reason) do
    stop_task(state.reader)
    stop_writer(state.writer)
    if state.scheduled, do: Process.cancel_timer(state.scheduled)
    name = state.connection_name
    cleanup = Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn -> Client.disconnect(name) end)

    state
    |> cancel_catalog_sync()
    |> cancel_provider_permission_check()
    |> lose_control(:enrollment)
    |> cancel_deadline()
    |> put_health({:error, reason})
    |> Map.merge(%{
      reader: nil,
      writer: nil,
      writing: false,
      probe_due: false,
      actions: ActionSession.configure(state.actions, nil, nil),
      provider: ProviderExchange.disconnect(state.provider),
      provider_publication: nil,
      enrollment_supported: false,
      enrollment_features: [],
      ui: Exchange.disconnect(state.ui),
      ui_catalog: CatalogCache.reset(state.ui_catalog),
      ui_scopes: Scopes.clear(state.ui_scopes),
      cleanup: cleanup,
      generation: nil,
      managed: nil,
      control: nil,
      pending: nil,
      phase: :cleanup,
      scheduled: nil
    })
  end

  defp lose_control(state, control) when is_nil(:erlang.map_get(control, state)), do: state

  defp lose_control(state, :enrollment),
    do: finish_control(state, :enrollment, {:error, :outcome_unknown})

  defp finish_control(state, control, result) do
    %{timer: timer, from: from} = Map.fetch!(state, control)
    Process.cancel_timer(timer)
    GenServer.reply(from, result)
    Map.put(state, control, nil)
  end

  defp schedule_reconnect(%{role: role} = state) when role in [:candidate, :draining],
    do: %{state | phase: :closed, connection_name: nil, scheduled: nil}

  defp schedule_reconnect(state) do
    timer = Process.send_after(self(), :connect, state.retry_delay_ms)

    %{
      state
      | phase: :disconnected,
        connection_name: nil,
        scheduled: timer,
        retry_delay_ms: min(state.retry_delay_ms * 2, 30_000)
    }
  end

  defp stop_task(nil), do: :ok
  defp stop_task(task), do: Task.shutdown(task, :brutal_kill)

  defp stop_writer(nil), do: :ok
  defp stop_writer(task), do: send(task.pid, :stop)

  defp put_health(state, result, response_time_us \\ nil) do
    {status, reason, software_version} =
      case result do
        {:ok, version} -> {:healthy, nil, version}
        {:error, reason} when reason in [:unreachable, :timeout] -> {:unreachable, reason, nil}
        {:error, reason} -> {:error, reason, nil}
      end

    %{
      state
      | health: %Health{
          status: status,
          reason: reason,
          checked_at: DateTime.utc_now(),
          response_time_us: if(status == :healthy, do: response_time_us),
          software_version: software_version
        },
        checked_monotonic: state.clock.()
    }
  end
end
