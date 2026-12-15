defmodule Zaq.Agent.MCP.SignalAdapter do
  @moduledoc """
  Sends jido_mcp plugin signals to agent processes and extracts results.

  MCP operations for live agents go through standard plugin signals. Pool
  cleanup after a vanished last subscriber reuses Jido's unregister Action.
  """

  alias Jido.MCP.Actions.UnregisterEndpoint
  alias Jido.MCP.Endpoint
  alias Zaq.Agent.MCP.Runtime
  alias Zaq.Agent.MCP.TimeoutTransition

  @default_timeout 15_000

  @doc """
  Dispatches an `mcp.ai.sync_tools` signal to discover and register an endpoint's tools on the agent server.

  Returns `{:ok, map}` with tool counts and results extracted from the agent state, or `{:error, reason}`.

  ## Examples

      iex> Zaq.Agent.MCP.SignalAdapter.sync_tools(:nonexistent_agent, :my_endpoint)
      {:error, :not_found}

  """
  @spec sync_tools(GenServer.server(), atom(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def sync_tools(server_ref, runtime_endpoint_id, opts \\ []) do
    signal =
      Jido.Signal.new!(
        "mcp.ai.sync_tools",
        %{
          endpoint_id: runtime_endpoint_id,
          agent_server: server_ref,
          prefix: Keyword.get(opts, :mcp_tool_prefix, ""),
          replace_existing: Keyword.get(opts, :mcp_tool_replace_existing, true)
        },
        source: "/zaq/mcp"
      )

    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case call_agent(server_ref, signal, timeout) do
      {:ok, agent} ->
        # We aligned with the Jido action returned map
        {:ok,
         Map.take(
           agent.state,
           [
             :endpoint_id,
             :discovered_count,
             :registered_count,
             :failed_count,
             :failed,
             :warnings,
             :skipped_count,
             :registered_tools
           ]
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Dispatches an `mcp.ai.unsync_tools` signal to remove an endpoint's tools from the agent server.

  Returns `{:ok, map}` with removal counts and results, or `{:error, reason}`.

  ## Examples

      iex> Zaq.Agent.MCP.SignalAdapter.unsync_tools(:nonexistent_agent, :my_endpoint)
      {:error, :not_found}

  """
  @spec unsync_tools(GenServer.server(), atom(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def unsync_tools(server_ref, runtime_endpoint_id, opts \\ []) do
    signal =
      Jido.Signal.new!(
        "mcp.ai.unsync_tools",
        %{
          endpoint_id: runtime_endpoint_id,
          agent_server: server_ref
        },
        source: "/zaq/mcp"
      )

    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case call_agent(Keyword.get(opts, :target_pid) || server_ref, signal, timeout) do
      {:ok, agent} ->
        # We aligned with the Jido action returned map
        {:ok,
         Map.take(agent.state, [
           :endpoint_id,
           :removed_count,
           :failed_count,
           :removed_tools,
           :failed,
           :purged_count,
           :retained_count,
           :purge_failed_count
         ])}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Ensures the shared MCP client pool uses the supplied endpoint configuration.

  `endpoint_attrs` is the full endpoint attribute map built by `Runtime.build_endpoint_attrs/2`.
  Unchanged definitions are reused. Changing a definition reconnects the client
  without removing any agent's tool subscriptions.

  ## Examples

      iex> Zaq.Agent.MCP.SignalAdapter.register_endpoint(:nonexistent_agent, %{})
      {:error, :not_found}

  """
  @spec register_endpoint(GenServer.server(), map(), keyword()) ::
          :ok | {:error, term()}
  def register_endpoint(server_ref, endpoint_attrs, opts \\ [])

  def register_endpoint(server_ref, %{endpoint_id: id, endpoint: attrs}, opts)
      when is_atom(id) and is_map(attrs) do
    case Endpoint.new(id, attrs) do
      {:ok, desired} -> ensure_registered(server_ref, desired, opts)
      {:error, _reason} -> {:error, :invalid_endpoint_definition}
    end
  end

  def register_endpoint(server_ref, endpoint_attrs, opts) do
    with {:ok, _agent} <- dispatch_registration(server_ref, endpoint_attrs, opts), do: :ok
  end

  defp ensure_registered(server_ref, desired, opts) do
    case TimeoutTransition.lookup(desired.id) do
      nil -> ensure_current_definition(server_ref, desired, opts)
      {:error, _reason} = error -> error
      _timeout -> {:error, :mcp_timeout_transition_in_progress}
    end
  end

  defp ensure_current_definition(server_ref, desired, opts) do
    case Runtime.fetch_endpoint(desired.id) do
      {:ok, ^desired} -> :ok
      {:ok, previous} -> replace_endpoint(server_ref, previous, desired, opts)
      {:error, :unknown_endpoint} -> register_and_verify(server_ref, desired, opts)
      {:error, reason} -> {:error, reason}
    end
  end

  defp replace_endpoint(server_ref, previous, desired, opts) do
    with {:ok, pid} <- replacement_target(server_ref) do
      timeout = max(previous.timeouts.request_ms, desired.timeouts.request_ms)

      TimeoutTransition.run(previous.id, timeout, pid, fn ->
        result = change_definition(pid, previous, desired, opts)
        settle_replacement(pid, previous, desired, opts, result)
      end)
    end
  end

  defp change_definition(pid, previous, desired, opts) do
    with :ok <- unregister_endpoint(pid, previous.id, opts),
         {:error, :unknown_endpoint} <- Runtime.fetch_endpoint(previous.id) do
      register_and_verify(pid, desired, opts)
    else
      {:ok, _endpoint} -> {:error, :endpoint_unregistration_not_applied}
      {:error, reason} -> {:error, reason}
    end
  end

  defp replacement_target(server_ref) do
    # Pin replacement and rollback to the same process, even if its name is reused.
    case GenServer.whereis(server_ref) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> {:error, :not_found}
    end
  end

  defp settle_replacement(_pid, _previous, _desired, _opts, :ok), do: :ok

  defp settle_replacement(pid, previous, desired, opts, {:error, reason}) do
    case read_after_mutation(pid, previous.id, reason) do
      {:ok, ^desired} -> :ok
      {:ok, ^previous} -> {:error, reason}
      {:error, :unknown_endpoint} -> restore_endpoint(pid, previous, opts, reason)
      {:ok, _other} -> {:error, {:endpoint_replacement_unresolved, reason, :definition_changed}}
      {:error, failure} -> {:error, {:endpoint_replacement_unresolved, reason, failure}}
    end
  end

  defp restore_endpoint(server_ref, previous, opts, reason) do
    case register_and_verify(server_ref, previous, opts) do
      :ok -> {:error, reason}
      {:error, restore_reason} -> verify_restore(server_ref, previous, reason, restore_reason)
    end
  end

  defp verify_restore(pid, previous, reason, restore_reason) do
    case read_after_mutation(pid, previous.id, restore_reason) do
      {:ok, ^previous} -> {:error, reason}
      _ -> {:error, {:endpoint_restore_failed, reason, restore_reason}}
    end
  end

  defp read_after_mutation(pid, id, {:agent_call_failed, :timeout}) do
    # A same-sender state call is ordered behind the timed-out signal. Until it
    # completes, a missing endpoint is not proof that it is safe to restore.
    with {:ok, _state} <-
           Runtime.mcp_call(:agent_call_failed, fn -> Jido.AgentServer.state(pid) end) do
      Runtime.fetch_endpoint(id)
    end
  end

  defp read_after_mutation(_pid, id, _reason), do: Runtime.fetch_endpoint(id)

  defp register_and_verify(server_ref, endpoint, opts) do
    attrs = %{endpoint_id: endpoint.id, endpoint: Map.from_struct(endpoint)}

    with {:ok, _agent} <- dispatch_registration(server_ref, attrs, opts) do
      # Signal delivery can succeed even when the action did not update the pool.
      case Runtime.fetch_endpoint(endpoint.id) do
        {:ok, ^endpoint} -> :ok
        {:error, {_, _}} = error -> error
        _ -> {:error, :endpoint_registration_not_applied}
      end
    end
  end

  defp dispatch_registration(server_ref, attrs, opts) do
    signal = Jido.Signal.new!("mcp.endpoint.register", attrs, source: "/zaq/mcp")
    call_agent(server_ref, signal, Keyword.get(opts, :timeout, @default_timeout))
  end

  defp call_agent(server_ref, signal, timeout) do
    Runtime.mcp_call(:agent_call_failed, fn ->
      Jido.AgentServer.call(server_ref, signal, timeout)
    end)
  end

  @doc """
  Dispatches an `mcp.endpoint.refresh` signal to reconnect and reload an already-registered endpoint.

  Returns `:ok` or `{:error, reason}`.

  ## Examples

      iex> Zaq.Agent.MCP.SignalAdapter.refresh_endpoint(:nonexistent_agent, :my_endpoint)
      {:error, :not_found}

  """
  @spec refresh_endpoint(GenServer.server(), atom(), keyword()) ::
          :ok | {:error, term()}
  def refresh_endpoint(server_ref, runtime_endpoint_id, opts \\ []) do
    signal =
      Jido.Signal.new!(
        "mcp.endpoint.refresh",
        %{
          endpoint_id: runtime_endpoint_id
        },
        source: "/zaq/mcp"
      )

    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case call_agent(server_ref, signal, timeout) do
      {:ok, _agent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Dispatches an `mcp.endpoint.unregister` signal to fully remove an endpoint from the agent server.

  Only called when the endpoint has no remaining subscribers in the `ProxyRegistry`.
  Returns `:ok` or `{:error, reason}`.

  ## Examples

      iex> Zaq.Agent.MCP.SignalAdapter.unregister_endpoint(:nonexistent_agent, :my_endpoint)
      {:error, :not_found}

  """
  @spec unregister_endpoint(GenServer.server(), atom(), keyword()) ::
          :ok | {:error, term()}
  def unregister_endpoint(server_ref, runtime_endpoint_id, opts \\ []) do
    signal =
      Jido.Signal.new!(
        "mcp.endpoint.unregister",
        %{
          endpoint_id: runtime_endpoint_id
        },
        source: "/zaq/mcp"
      )

    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case call_agent(Keyword.get(opts, :target_pid) || server_ref, signal, timeout) do
      {:ok, _agent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Removes the pooled definition after runtime sync confirms there are no subscribers."
  def unregister_orphan_endpoint(id) do
    case Runtime.mcp_call(:client_pool_unavailable, fn ->
           UnregisterEndpoint.run(%{endpoint_id: id}, %{})
         end) do
      {:ok, _result} -> :ok
      {:error, :unknown_endpoint} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
