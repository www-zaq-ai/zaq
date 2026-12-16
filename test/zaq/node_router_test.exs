defmodule Zaq.NodeRouterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Zaq.{Event, EventHop, NodeRouter}

  @pubsub Zaq.PubSub
  @topic "node_router:events"

  describe "supervisor_map/0" do
    test "returns a map of all expected roles" do
      map = NodeRouter.supervisor_map()

      assert Map.has_key?(map, :agent)
      assert Map.has_key?(map, :ingestion)
      assert Map.has_key?(map, :storage)
      assert Map.has_key?(map, :channels)
      assert Map.has_key?(map, :engine)
      assert Map.has_key?(map, :bo)
    end

    test "maps roles to correct supervisors" do
      map = NodeRouter.supervisor_map()

      assert map[:agent] == Zaq.Agent.Supervisor
      assert map[:ingestion] == Zaq.Ingestion.Supervisor
      assert map[:storage] == Zaq.Storage.Supervisor
      assert map[:channels] == Zaq.Channels.Supervisor
      assert map[:engine] == Zaq.Engine.Supervisor
      assert map[:bo] == ZaqWeb.Endpoint
    end
  end

  describe "find_node/1" do
    test "returns local node when supervisor is running locally" do
      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn
          :my_supervisor -> self()
          _ -> nil
        end,
        rpc_call_fn: fn _n, Process, :whereis, [_supervisor] -> nil end
      }

      assert NodeRouter.find_node(:my_supervisor, runtime) == :local@host
    end

    test "returns remote node when supervisor is absent locally" do
      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn
          ZaqWeb.Endpoint -> self()
          _ -> nil
        end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [:my_supervisor] -> spawn(fn -> :ok end)
          _n, Process, :whereis, [_supervisor] -> nil
        end
      }

      assert NodeRouter.find_node(:my_supervisor, runtime) == :remote@host
    end

    test "returns nil when no node owns the supervisor" do
      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:down@host, :empty@host] end,
        whereis_fn: fn
          ZaqWeb.Endpoint -> self()
          _ -> nil
        end,
        rpc_call_fn: fn
          :down@host, Process, :whereis, [_supervisor] -> {:badrpc, :nodedown}
          :empty@host, Process, :whereis, [_supervisor] -> nil
        end
      }

      assert NodeRouter.find_node(:my_supervisor, runtime) == nil
    end
  end

  describe "dispatch/1" do
    test "a confidential RPC budget bounds both discovery and execution" do
      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        rpc_call_with_timeout_fn: fn
          :remote@host, Process, :whereis, [Zaq.Engine.Supervisor], timeout ->
            send(self(), {:discovery_timeout, timeout})
            self()

          :remote@host, Zaq.Engine.Api, :handle_event, [_event, :test_action, nil], timeout ->
            send(self(), {:execution_timeout, timeout})
            {:badrpc, :timeout}
        end
      }

      event =
        Event.new(%{}, :engine,
          target_node: :remote@host,
          opts: [confidential: true, action: :test_action, rpc_timeout_ms: 5_000]
        )

      assert %{response: {:error, {:rpc_failed, :remote@host, :timeout}}} =
               NodeRouter.dispatch(event, runtime)

      assert_received {:discovery_timeout, discovery}
      assert_received {:execution_timeout, execution}
      assert discovery in 1..5_000
      assert execution in 1..discovery
    end

    test "confidential hops can select an exact node without falling back to the local role" do
      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> self() end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            self()

          :remote@host, Zaq.Agent.Api, :handle_event, [event, :test_action, nil] ->
            %{event | response: :remote}
        end
      }

      event =
        Event.new(%{}, :agent,
          target_node: :remote@host,
          opts: [confidential: true, action: :test_action]
        )

      assert NodeRouter.dispatch(event, runtime).response == :remote

      for target <- [:missing@host, :only] do
        unavailable = put_in(event.next_hop.target_node, target)

        assert NodeRouter.dispatch(unavailable, runtime).response ==
                 {:error, {:service_unavailable, :agent}}
      end

      untrusted = %{event | opts: [action: :test_action]}

      assert NodeRouter.dispatch(untrusted, runtime).response ==
               {:error, {:service_unavailable, :agent}}
    end

    test "dispatches invoke events locally" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: :invoke]
        )

      result = NodeRouter.dispatch(event)
      assert %Event{} = result
      assert result.response == "HELLO"
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :bo
    end

    test "dispatches invoke events remotely and returns routed event" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent,
          opts: [action: :invoke]
        )

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host, Zaq.Agent.Api, :handle_event, [%Event{} = routed, :invoke, _api_opts] ->
            %{routed | response: "HELLO FROM REMOTE"}
        end
      }

      result = NodeRouter.dispatch(event, runtime)
      assert %Event{} = result
      assert result.response == "HELLO FROM REMOTE"
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :agent
    end

    test "returns service_unavailable when dispatch target role has no running supervisor" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :storage,
          opts: [action: :invoke]
        )

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn _n, Process, :whereis, [_supervisor] -> nil end
      }

      result = NodeRouter.dispatch(event, runtime)

      assert %Event{} = result
      assert result.response == {:error, {:service_unavailable, :storage}}
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :storage
    end

    test "recursively dispatches when handler returns event with a new next_hop" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent,
          opts: [action: :invoke]
        )

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn
          ZaqWeb.Endpoint -> self()
          _ -> nil
        end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host, Process, :whereis, [_supervisor] ->
            nil

          :remote@host, Zaq.Agent.Api, :handle_event, [%Event{} = routed, :invoke, _api_opts] ->
            %{
              routed
              | request: %{module: String, function: :reverse, args: ["abcd"]},
                next_hop: EventHop.new(:bo, :sync, DateTime.utc_now())
            }
        end
      }

      result = NodeRouter.dispatch(event, runtime)

      assert %Event{} = result
      assert result.response == "dcba"
      assert length(result.hops) == 2
      assert Enum.at(result.hops, 0).destination == :agent
      assert Enum.at(result.hops, 1).destination == :bo
      assert result.next_hop == nil
    end

    test "returns invalid_event_response when remote handler does not return event" do
      event = Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent)

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host, Zaq.Agent.Api, :handle_event, [_event, :invoke, _api_opts] ->
            :not_an_event
        end
      }

      result = NodeRouter.dispatch(event, runtime)

      assert result.response == {:error, {:invalid_event_response, :remote@host, :not_an_event}}
    end

    test "wraps remote badrpc failures in the event response" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent,
          opts: [action: :invoke]
        )

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host, Zaq.Agent.Api, :handle_event, [%Event{}, :invoke, _api_opts] ->
            {:badrpc, :timeout}
        end
      }

      result = NodeRouter.dispatch(event, runtime)

      assert %Event{} = result

      assert result.response == {:error, {:rpc_failed, :remote@host, :timeout}}
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :agent
    end

    test "bounds discovery without truncating remote role execution" do
      event = Event.new(%{}, :agent, opts: [action: :run_pipeline])
      test_pid = self()

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_with_timeout_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor], timeout ->
            send(test_pid, {:discovery_timeout, timeout})
            spawn(fn -> :ok end)

          :remote@host, Zaq.Agent.Api, :handle_event, [routed, :run_pipeline, nil], timeout ->
            send(test_pid, {:execution_timeout, timeout})
            %{routed | response: :completed}
        end
      }

      assert %{response: :completed} = NodeRouter.dispatch(event, runtime)
      assert_receive {:discovery_timeout, 30_000}
      assert_receive {:execution_timeout, :infinity}
    end

    test "returns the consumed event immediately for async hops" do
      event = %Event{
        request: %{module: String, function: :upcase, args: ["hello"]},
        next_hop: %EventHop{destination: :bo, type: :async, timestamp: DateTime.utc_now()},
        opts: [action: :invoke],
        trace_id: Ecto.UUID.generate()
      }

      result = NodeRouter.dispatch(event)

      assert %Event{} = result
      assert result.response == nil
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :bo
    end

    test "executes async remote hops in background and returns immediately" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent,
          type: :async,
          opts: [action: :invoke]
        )

      parent = self()

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Agent.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host, Zaq.Agent.Api, :handle_event, [%Event{} = routed, :invoke, _api_opts] ->
            send(parent, {:async_remote_called, routed.trace_id})
            %{routed | response: "HELLO FROM REMOTE"}
        end
      }

      result = NodeRouter.dispatch(event, runtime)
      trace_id = event.trace_id

      assert %Event{} = result
      assert result.trace_id == trace_id
      assert result.response == nil
      assert result.next_hop == nil
      assert length(result.hops) == 1
      assert hd(result.hops).destination == :agent
      assert_receive {:async_remote_called, ^trace_id}
    end

    test "logs and emits telemetry when async dispatch fails" do
      event =
        Event.new(
          %{provider: "telegram", channel_id: "chan-1", request_id: "req-1", body: "working"},
          :channels,
          type: :async,
          opts: [action: :upsert_message]
        )

      telemetry_handler_id = "node-router-async-failed-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        telemetry_handler_id,
        [:zaq, :node_router, :async, :failed],
        fn event_name, measurements, metadata, _config ->
          send(test_pid, {:node_router_async_failed, event_name, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(telemetry_handler_id) end)

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Channels.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host,
          Zaq.Channels.Api,
          :handle_event,
          [%Event{} = routed, :upsert_message, _] ->
            %{routed | response: {:error, :edit_failed}}
        end,
        async_start_fn: fn fun ->
          fun.()
          {:ok, self()}
        end
      }

      log =
        capture_log([level: :error], fn ->
          result = NodeRouter.dispatch(event, runtime)

          assert %Event{} = result
          assert result.response == nil
        end)

      assert log =~ "[NodeRouter] async dispatch failed"
      assert log =~ "role=channels"
      assert log =~ "action=upsert_message"
      assert log =~ "provider=\"telegram\""
      assert log =~ "channel_id=\"chan-1\""
      assert log =~ "request_id=\"req-1\""

      assert_receive {:node_router_async_failed, [:zaq, :node_router, :async, :failed],
                      %{count: 1}, metadata}

      assert metadata.role == :channels
      assert metadata.action == :upsert_message
      assert metadata.target == :remote@host
      assert metadata.provider == "telegram"
      assert metadata.channel_id == "chan-1"
      assert metadata.request_id == "req-1"
      assert is_binary(metadata.trace_id)
    end

    test "logs async failure with nil request metadata when request is not a map" do
      event = %Event{
        request: :not_a_map,
        next_hop: %EventHop{destination: :channels, type: :async, timestamp: DateTime.utc_now()},
        opts: [action: :upsert_message],
        trace_id: Ecto.UUID.generate(),
        hops: []
      }

      telemetry_handler_id = "node-router-async-failed-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        telemetry_handler_id,
        [:zaq, :node_router, :async, :failed],
        fn event_name, measurements, metadata, _config ->
          send(test_pid, {:node_router_async_failed, event_name, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(telemetry_handler_id) end)

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Channels.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host,
          Zaq.Channels.Api,
          :handle_event,
          [%Event{} = routed, :upsert_message, _] ->
            %{routed | response: {:error, :edit_failed}}
        end,
        async_start_fn: fn fun ->
          fun.()
          {:ok, self()}
        end
      }

      log =
        capture_log([level: :error], fn ->
          result = NodeRouter.dispatch(event, runtime)

          assert %Event{} = result
          assert result.response == nil
        end)

      assert log =~ "[NodeRouter] async dispatch failed"
      assert log =~ "provider=nil"
      assert log =~ "channel_id=nil"
      assert log =~ "request_id=nil"

      assert_receive {:node_router_async_failed, [:zaq, :node_router, :async, :failed],
                      %{count: 1}, metadata}

      assert metadata.provider == nil
      assert metadata.channel_id == nil
      assert metadata.request_id == nil
    end

    test "uses :unknown role in async failure metadata when hops list has invalid last entry" do
      event = %Event{
        request: %{provider: "telegram"},
        next_hop: %EventHop{destination: :channels, type: :async, timestamp: DateTime.utc_now()},
        opts: [action: :upsert_message],
        trace_id: Ecto.UUID.generate(),
        hops: [:bad_hop_shape]
      }

      telemetry_handler_id = "node-router-async-failed-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        telemetry_handler_id,
        [:zaq, :node_router, :async, :failed],
        fn event_name, measurements, metadata, _config ->
          send(test_pid, {:node_router_async_failed, event_name, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(telemetry_handler_id) end)

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Channels.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host,
          Zaq.Channels.Api,
          :handle_event,
          [%Event{} = routed, :upsert_message, _] ->
            %{routed | hops: [:bad_hop_shape], response: {:error, :edit_failed}}
        end,
        async_start_fn: fn fun ->
          fun.()
          {:ok, self()}
        end
      }

      log =
        capture_log([level: :error], fn ->
          result = NodeRouter.dispatch(event, runtime)

          assert %Event{} = result
          assert result.response == nil
        end)

      assert log =~ "[NodeRouter] async dispatch failed"
      assert log =~ "role=unknown"

      assert_receive {:node_router_async_failed, [:zaq, :node_router, :async, :failed],
                      %{count: 1}, metadata}

      assert metadata.role == :unknown
      assert metadata.target == :remote@host
      assert metadata.action == :upsert_message
    end

    test "uses :unknown role in async failure metadata when hops is not a list" do
      event = %Event{
        request: %{provider: "telegram"},
        next_hop: %EventHop{destination: :channels, type: :async, timestamp: DateTime.utc_now()},
        opts: [action: :upsert_message],
        trace_id: Ecto.UUID.generate(),
        hops: []
      }

      telemetry_handler_id = "node-router-async-failed-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        telemetry_handler_id,
        [:zaq, :node_router, :async, :failed],
        fn event_name, measurements, metadata, _config ->
          send(test_pid, {:node_router_async_failed, event_name, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(telemetry_handler_id) end)

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn
          :remote@host, Process, :whereis, [Zaq.Channels.Supervisor] ->
            spawn(fn -> :ok end)

          :remote@host,
          Zaq.Channels.Api,
          :handle_event,
          [%Event{} = routed, :upsert_message, _] ->
            %{routed | hops: nil, response: {:error, :edit_failed}}
        end,
        async_start_fn: fn fun ->
          fun.()
          {:ok, self()}
        end
      }

      log =
        capture_log([level: :error], fn ->
          result = NodeRouter.dispatch(event, runtime)

          assert %Event{} = result
          assert result.response == nil
        end)

      assert log =~ "[NodeRouter] async dispatch failed"

      assert_receive {:node_router_async_failed, [:zaq, :node_router, :async, :failed],
                      %{count: 1}, metadata}

      assert metadata.role == :unknown
      assert metadata.action == :upsert_message
      assert metadata.target == :remote@host
      assert metadata.provider == "telegram"
    end

    test "passes a hop-consumed event to local handler" do
      event =
        Event.new(%{module: Kernel, function: :self, args: []}, :bo, opts: [action: :invoke])

      result = NodeRouter.dispatch(event)

      assert result.response == self()
      assert result.next_hop == nil
      assert length(result.hops) == 1
    end

    test "normalizes non-atom action in opts to invoke" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: "bad"]
        )

      result = NodeRouter.dispatch(event)

      assert result.response == "HELLO"
    end

    test "normalizes non-list opts to invoke via fallback" do
      event = %Event{
        request: %{module: String, function: :upcase, args: ["hello"]},
        next_hop: %EventHop{destination: :bo, type: :sync, timestamp: DateTime.utc_now()},
        opts: %{action: :invoke},
        trace_id: Ecto.UUID.generate(),
        hops: []
      }

      result = NodeRouter.dispatch(event)

      assert result.response == "HELLO"
    end

    test "append_current_hop ignores invalid hop list shape" do
      event = %Event{
        request: %{module: String, function: :upcase, args: ["hello"]},
        next_hop: %EventHop{destination: :bo, type: :sync, timestamp: DateTime.utc_now()},
        opts: [action: :invoke],
        trace_id: Ecto.UUID.generate(),
        hops: nil
      }

      result = NodeRouter.dispatch(event)

      assert result.response == "HELLO"
      assert result.hops == nil
    end

    test "returns invalid_event when next_hop is nil" do
      event = %Event{
        request: %{module: String, function: :upcase, args: ["hello"]},
        next_hop: nil,
        opts: [action: :invoke],
        trace_id: Ecto.UUID.generate(),
        hops: []
      }

      result = NodeRouter.dispatch(event)

      assert result.response == {:error, {:invalid_event, :missing_or_invalid_next_hop}}
    end

    test "returns invalid_event when next_hop has invalid shape" do
      event = %Event{
        request: %{module: String, function: :upcase, args: ["hello"]},
        next_hop: %{destination: :bo},
        opts: [action: :invoke],
        trace_id: Ecto.UUID.generate(),
        hops: []
      }

      result = NodeRouter.dispatch(event)

      assert result.response == {:error, {:invalid_event, :missing_or_invalid_next_hop}}
    end

    test "find_node/1 delegates to default runtime" do
      assert NodeRouter.find_node(ZaqWeb.Endpoint) == node()
    end
  end

  describe "dispatch_all/2" do
    test "fans out synchronously to every discovered role owner" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :agent,
          opts: [action: :invoke]
        )

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote_a@host, :remote_b@host] end,
        whereis_fn: fn Zaq.Agent.Supervisor -> self() end,
        rpc_call_fn: fn
          remote, Process, :whereis, [Zaq.Agent.Supervisor]
          when remote in [:remote_a@host, :remote_b@host] ->
            self()

          remote, Zaq.Agent.Api, :handle_event, [%Event{} = routed, :invoke, nil] ->
            %{routed | response: {:ack, remote}}
        end
      }

      assert {:ok, acknowledgments} = NodeRouter.dispatch_all(event, runtime)

      assert Enum.map(acknowledgments, & &1.response) == [
               "HELLO",
               {:ack, :remote_a@host},
               {:ack, :remote_b@host}
             ]

      assert Enum.all?(acknowledgments, &is_nil(&1.next_hop))
    end

    test "returns explicit errors for failed discovery and zero targets" do
      event = Event.new(%{}, :agent, opts: [action: :connect_credential_mutated])

      failed = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:partitioned@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_fn: fn :partitioned@host, Process, :whereis, [_] ->
          {:badrpc, :nodedown}
        end
      }

      assert NodeRouter.dispatch_all(event, failed) ==
               {:error, {:node_discovery_failed, :partitioned@host}}

      zero = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [] end,
        whereis_fn: fn _ -> nil end
      }

      assert NodeRouter.dispatch_all(event, zero) ==
               {:error, {:service_unavailable, :agent}}
    end
  end

  describe "default RPC transport" do
    test "uses default RPC for discovery and role execution on this VM" do
      actual_node = node()
      assert is_pid(Process.whereis(ZaqWeb.Endpoint))

      current_node =
        if actual_node == :router_probe_a@host do
          :router_probe_b@host
        else
          :router_probe_a@host
        end

      event =
        Event.new(%{probe: :default_rpc}, :bo,
          timestamp: ~U[2026-01-01 00:00:00Z],
          trace_id: "default-rpc-trace",
          actor: %{actor: :coverage_test},
          assigns: %{assigns: :coverage_test},
          opts: [action: :unsupported_node_router_coverage_action, confidential: true]
        )

      runtime = %{
        current_node_fn: fn -> current_node end,
        node_list_fn: fn -> [actual_node] end,
        whereis_fn: fn _ -> nil end
      }

      result = NodeRouter.dispatch(event, runtime)

      assert %Event{} = result

      assert result.response ==
               {:error, {:unsupported_action, :unsupported_node_router_coverage_action}}

      assert result.request == event.request
      assert result.assigns == event.assigns
      assert result.opts == event.opts
      assert result.trace_id == event.trace_id
      assert result.actor == event.actor
      assert result.next_hop == nil
      assert result.hops == [event.next_hop]
    end
  end

  describe "invoke/5 compatibility" do
    test "invoke preserves remote RPC failure details" do
      marker = make_ref()
      owner = self()

      runtime = %{
        current_node_fn: fn -> :local@host end,
        node_list_fn: fn -> [:remote@host] end,
        whereis_fn: fn _ -> nil end,
        rpc_call_with_timeout_fn: fn
          :remote@host, Process, :whereis, [ZaqWeb.Endpoint], 30_000 ->
            send(owner, {marker, {:discovery, :remote@host, 30_000}})
            owner

          :remote@host, Zaq.Bo.Api, :handle_event, [%Event{} = routed, :invoke, nil], :infinity ->
            send(owner, {marker, {:execution, routed, :infinity}})
            {:badrpc, :timeout}

          node, module, function, args, timeout ->
            send(owner, {marker, {:unexpected_call, {node, module, function, args, timeout}}})
            nil
        end
      }

      assert NodeRouter.invoke(:bo, String, :upcase, ["hello"], runtime) ==
               {:error, {:rpc_failed, :remote@host, :timeout}}

      assert_received {^marker, {:discovery, :remote@host, 30_000}}
      assert_received {^marker, {:execution, %Event{} = routed, :infinity}}
      assert routed.request == %{module: String, function: :upcase, args: ["hello"]}
      assert routed.next_hop == nil
      assert [%EventHop{destination: :bo, type: :sync}] = routed.hops
      assert is_binary(routed.trace_id)
      refute_received {^marker, {:unexpected_call, _}}
    end
  end

  describe "PubSub broadcast side-channel" do
    setup do
      Phoenix.PubSub.subscribe(@pubsub, @topic)
      :ok
    end

    test "dispatch/1 broadcasts {:node_router_event, event} to node_router:events topic" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: :invoke]
        )

      NodeRouter.dispatch(event)

      assert_receive {:node_router_event, received_event}
      assert received_event.trace_id == event.trace_id
      assert received_event.next_hop == event.next_hop
      assert received_event.hops == event.hops
    end

    test "fire/1 broadcasts without routing" do
      event = Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo)

      assert NodeRouter.fire(event) == event

      assert_receive {:node_router_event, ^event}
      refute_receive {:node_router_event, _}
    end

    test "dispatch/1 still broadcasts when event name is nil" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: :invoke]
        )

      assert event.name == nil

      NodeRouter.dispatch(event)

      assert_receive {:node_router_event, received_event}
      assert received_event.trace_id == event.trace_id
    end

    test "dispatch/1 broadcasts when event has a name" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: :invoke],
          name: :manual_trigger
        )

      NodeRouter.dispatch(event)

      assert_receive {:node_router_event, received_event}
      assert received_event.name == :manual_trigger
    end

    test "broadcast does not change the returned event" do
      event =
        Event.new(%{module: String, function: :upcase, args: ["hello"]}, :bo,
          opts: [action: :invoke]
        )

      result = NodeRouter.dispatch(event)

      assert result.response == "HELLO"
      assert result.trace_id == event.trace_id
    end
  end
end
