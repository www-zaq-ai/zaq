defmodule Zaq.Agent.ExecutorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Zaq.Agent.Executor

  alias Jido.AI.Context, as: AIContext
  alias Zaq.Agent.{Executor, Factory, OpaqueAliases}
  alias Zaq.Channels.Api, as: ChannelsApi
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.ToolStep
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Materialization.Handle

  defmodule StubAgent do
    def get_active_agent(_agent_id), do: {:ok, %{id: 77, name: "Stub Agent"}}
  end

  defmodule StubServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(configured_agent, server_id, context, opts) do
      actor = Keyword.fetch!(opts, :actor)
      send(self(), {:ensured_actor, actor})
      send(self(), {:ensure_server, configured_agent, server_id, context})
      send(self(), {:history_binding, Keyword.get(opts, :history_binding)})
      {:ok, ExecutorTest.start_runtime()}
    end
  end

  defmodule StubFactory do
    def ask_with_config(_server, _content, _configured_agent, _opts \\ []),
      do: {:ok, %{request: :request, events: [completed_event("stubbed answer")]}}

    defp completed_event(result, usage \\ %{}) do
      %{kind: :request_completed, at_ms: 10, data: %{result: result, usage: usage}}
    end
  end

  defmodule CoverageStubAgent do
    def get_active_agent(_agent_id),
      do: {:ok, %{id: 77, name: "Stub Agent", job: "Configured job"}}
  end

  defmodule CoverageStubServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(configured_agent, server_id, context, opts) do
      actor = Keyword.fetch!(opts, :actor)
      send(self(), {:ensured_actor, actor})
      send(self(), {:coverage_ensure_server, configured_agent, server_id, context})
      send(self(), {:history_binding, Keyword.get(opts, :history_binding)})
      {:ok, ExecutorTest.start_runtime()}
    end
  end

  defmodule CredentialOwnerServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(configured_agent, server_id, context, opts) do
      actor = Keyword.fetch!(opts, :actor)
      send(self(), {:credential_owner_server, configured_agent, server_id, context, actor})
      {:ok, ExecutorTest.start_runtime()}
    end

    def credential_dependency(server_id) do
      send(self(), {:credential_dependency_lookup, server_id})
      %{owner_type: "person"}
    end
  end

  defmodule CredentialDependencyExitServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(_agent, server_id, _context, _opts) do
      send(self(), {:credential_dependency_exit_server, server_id})
      {:ok, ExecutorTest.start_runtime()}
    end

    def credential_dependency(server_id) do
      send(self(), {:credential_dependency_exit_lookup, server_id})
      exit(:credential_dependency_unavailable)
    end
  end

  defmodule StopExitServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(_agent, server_id, _context, _opts) do
      send(self(), {:stop_exit_server, server_id})
      {:ok, ExecutorTest.start_runtime()}
    end

    def stop_server_if_current(_agent, server_id, runtime_pid) do
      send(self(), {:stop_exit_attempt, server_id, runtime_pid})
      exit(:stop_unavailable)
    end
  end

  defmodule MalformedViaServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(_agent, server_id, _context, _opts) do
      ExecutorTest.start_runtime()
      {:ok, {:via, __MODULE__, server_id}}
    end

    def whereis_name(_server_id), do: raise("invalid via server reference")
  end

  defmodule ExitingViaServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(_agent, server_id, _context, _opts) do
      ExecutorTest.start_runtime()
      {:ok, {:via, __MODULE__, server_id}}
    end

    def whereis_name(_server_id), do: exit(:via_lookup_failed)
  end

  defmodule ViaTupleServerManager do
    alias Zaq.Agent.ExecutorTest

    def ensure_server(configured_agent, server_id, context, opts) do
      actor = Keyword.fetch!(opts, :actor)
      send(self(), {:ensured_actor, actor})
      send(self(), {:coverage_ensure_server, configured_agent, server_id, context})
      ref = {:via, Registry, {Zaq.Agent.Jido.Registry, server_id}}
      ExecutorTest.start_runtime(name: ref)
      {:ok, ref}
    end
  end

  defmodule CurrentAttachmentAction do
    def schema do
      Zoi.object(%{
        materialization_handle: Handle.zoi_type()
      })
    end
  end

  defmodule CoverageStubFactory do
    def ask_with_config(_server, content, configured_agent, opts \\ []) do
      send(self(), {
        :coverage_ask,
        content,
        configured_agent,
        Keyword.get(opts, :tool_context)
      })

      case Process.get(:coverage_await_result, {:ok, %{result: "stubbed answer"}}) do
        {:ok, response} ->
          {:ok, %{request: :coverage_request, events: [completed_event(response)]}}

        {:error, reason} ->
          {:ok, %{request: :coverage_request, events: [failed_event(reason)]}}
      end
    end

    defp completed_event(%{result: result, usage: usage}) do
      %{kind: :request_completed, at_ms: 10, data: %{result: result, usage: usage}}
    end

    defp completed_event(%{"result" => %{"usage" => usage}} = result) do
      %{kind: :request_completed, at_ms: 10, data: %{result: result, usage: usage}}
    end

    defp completed_event(%{result: result}) do
      %{kind: :request_completed, at_ms: 10, data: %{result: result}}
    end

    defp completed_event(result) do
      %{kind: :request_completed, at_ms: 10, data: %{result: result}}
    end

    defp failed_event(reason) do
      %{kind: :request_failed, at_ms: 10, data: %{error: reason}}
    end
  end

  defmodule CoverageStubStatus do
    def broadcast(incoming, status, message, node_router) do
      send(self(), {:coverage_status, incoming, status, message, node_router})
      Process.get(:coverage_status_result, :ok)
    end
  end

  defmodule StubNodeRouter do
    def dispatch(%Zaq.Event{} = event), do: %{event | response: :ok}
  end

  defmodule ManagedPolicyFailureRouter do
    alias Zaq.ConnectorConfig.LiveUpdates

    def dispatch(%Zaq.Event{opts: opts} = event) do
      if opts[:action] == :resolve_live_update_policy do
        send(
          self(),
          {:managed_policy_resolution, event.actor, event.request.routing_context, opts}
        )

        case Process.get(:managed_policy_failure) do
          :raise ->
            raise "policy unavailable"

          :exit ->
            exit(:policy_router_unavailable)

          {:invalid, field, value} ->
            %{event | response: {:ok, Map.put(LiveUpdates.defaults(), field, value)}}
        end
      else
        StubNodeRouter.dispatch(event)
      end
    end
  end

  defmodule PolicyRouter do
    alias Zaq.ConnectorConfig.LiveUpdates

    def dispatch(%Zaq.Event{opts: opts} = event) do
      if opts[:action] == :resolve_live_update_policy do
        send(self(), {:resolved_stream_policy, event.request.routing_context, event.actor, opts})

        policy =
          case event.request.routing_context.channel_config_id do
            2 -> Map.put(LiveUpdates.defaults(), "enabled", false)
            _ -> LiveUpdates.defaults()
          end

        %{event | response: {:ok, policy}}
      else
        %{event | response: :ok}
      end
    end
  end

  defmodule PublishedAnswerFactory do
    def ask_with_config(_server, _content, _agent, _opts) do
      {:ok,
       %{
         request: :request,
         events: [
           %{
             kind: :llm_delta,
             at_ms: 100,
             data: %{chunk_type: :content, delta: "An answer long enough to publish"}
           },
           %{
             kind: :request_failed,
             at_ms: 101,
             data: %{error: ReqLLM.Error.API.Stream.exception(reason: "closed", cause: nil)}
           }
         ]
       }}
    end
  end

  defmodule MalformedAdmissionRouter do
    def dispatch(%Zaq.Event{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :unexpected}}}

    def dispatch(%Zaq.Event{} = event), do: %{event | response: :ok}
  end

  defmodule PartialFailureFactory do
    def ask_with_config(_server, _content, _agent, opts) do
      scenario = opts[:tool_context].incoming.content
      prefix = "An answer long enough to publish."

      chunks =
        case scenario do
          "whitespace" ->
            [{100, :content, String.duplicate(" \n", 21)}]

          "reasoning-only" ->
            [{100, :thinking, "Private reasoning long enough to publish."}]

          "tail-with-reasoning" ->
            [
              {100, :content, prefix},
              {110, :content, " The remaining answer."},
              {200, :thinking, "Private reasoning long enough to publish."}
            ]

          "tail" ->
            [{100, :content, prefix}, {110, :content, " The remaining answer."}]
        end

      events =
        Enum.map(chunks, fn {at, type, text} ->
          %{kind: :llm_delta, at_ms: at, data: %{chunk_type: type, delta: text}}
        end)

      failure = %{
        kind: :request_failed,
        at_ms: 210,
        data: %{error: ReqLLM.Error.API.Stream.exception(reason: "closed", cause: nil)}
      }

      {:ok, %{request: :request, events: events ++ [failure]}}
    end
  end

  defmodule PartialDeliveryRouter do
    alias Zaq.ConnectorConfig.LiveUpdates

    def dispatch(%Zaq.Event{opts: opts} = event) do
      case opts[:action] do
        :resolve_live_update_policy ->
          %{event | response: {:ok, LiveUpdates.defaults()}}

        :upsert_message ->
          send(self(), {:partial_publication, event.request})
          %{event | response: {:ok, %{message_id: "partial-answer"}}}

        _ ->
          %{event | response: :ok}
      end
    end
  end

  defmodule PartialDeliveryBridge do
    def bridge_for(_provider), do: __MODULE__
    def fetch_connection_details(_provider), do: %{}

    def send_reply(outgoing, _details) do
      send(self(), {:terminal_publication, outgoing})
      :ok
    end
  end

  defmodule AdmissionMustNotAskFactory do
    def ask_with_config(_server, _content, _configured_agent, _opts),
      do: send(self(), :unexpected_factory_ask)
  end

  defmodule DirectBusyFactory do
    def ask_with_config(runtime, _content, _configured_agent, _opts) do
      send(self(), {:direct_busy_factory_called, runtime})
      {:error, {:rejected, :busy}}
    end
  end

  defmodule NativeFailureFactory do
    def ask_with_config(_server, _content, _agent, _opts) do
      {:ok,
       %{
         request: :request,
         events: [
           %{kind: :request_started, at_ms: 0, data: %{}},
           %{kind: :request_failed, at_ms: 1, data: %{error: :cancelled}}
         ]
       }}
    end
  end

  defmodule NativeStartStatus do
    def broadcast(incoming, _stage, _message, _router), do: incoming

    def broadcast(incoming, :execution_started, _message, _router, _opts),
      do: put_in(incoming.metadata[:status_message_id], "native-assistant")
  end

  def start_runtime(opts \\ []) do
    ExUnit.Callbacks.start_supervised!(%{
      id: make_ref(),
      start: {Agent, :start_link, [fn -> %{} end, opts]}
    })
  end

  defmodule MissingRuntimeServerManager do
    def ensure_server(_agent, _server_id, _context, _opts),
      do: {:ok, :executor_test_missing_runtime}
  end

  @incoming %Incoming{content: "hello", channel_id: "bo-test", provider: :web}

  @base_opts [
    event: %Zaq.Event{
      request: nil,
      next_hop: nil,
      actor: %{kind: :anonymous, subject: "executor-test"}
    },
    agent_id: "stub",
    agent_module: StubAgent,
    server_manager_module: StubServerManager,
    factory_module: StubFactory,
    node_router: StubNodeRouter
  ]

  @base_incoming %Incoming{content: "q", channel_id: "c", provider: :web}

  defmodule ToolStepFactory do
    def ask_with_config(_server, _content, _agent, opts) do
      mode = opts[:tool_context].incoming.content

      start = %{
        kind: :tool_started,
        at_ms: 1,
        tool_call_id: "pending",
        data: %{tool_name: "search"}
      }

      completed = %{
        kind: :tool_completed,
        at_ms: 2,
        tool_call_id: "finished",
        data: %{tool_name: "search", result: {:error, :denied}}
      }

      tail =
        case mode do
          "success" ->
            [%{kind: :request_completed, at_ms: 4, data: %{result: "done"}}]

          "cancelled" ->
            [%{kind: :request_cancelled, at_ms: 4, data: %{}}]

          "suppressed" ->
            [
              %{
                kind: :llm_delta,
                at_ms: 3,
                data: %{delta: "Some answer already delivered", chunk_type: :content}
              },
              %{
                kind: :request_failed,
                at_ms: 4,
                data: %{error: ReqLLM.Error.API.Stream.exception(reason: "closed", cause: nil)}
              }
            ]

          "failure" ->
            [%{kind: :request_failed, at_ms: 4, data: %{error: {:react_worker_exit, :killed}}}]
        end

      {:ok, %{request: :request, events: [start, completed] ++ tail}}
    end
  end

  defmodule ToolStepStatus do
    def broadcast(incoming, _stage, _text, _router), do: incoming

    def broadcast(incoming, _stage, _text, _router, opts) do
      send(self(), {:public_tool_snapshot, opts[:tool_steps]})
      put_in(incoming.metadata[:status_message_id], "status")
    end
  end

  defmodule SourceFactory do
    alias Zaq.Agent.ExecutorTest.ToolStepFactory

    def ask_with_config(server, content, agent, opts) do
      {:ok, request} = ToolStepFactory.ask_with_config(server, content, agent, opts)

      source_event = %{
        kind: :tool_completed,
        at_ms: 0,
        tool_call_id: "sources",
        data: %{tool_name: "knowledge", result: {:ok, %{sources: ["returned.md"]}, []}}
      }

      {:ok, %{request | events: [source_event | request.events]}}
    end
  end

  test "Executor preserves declared sources on success and partial terminal paths" do
    for mode <- ~w(success failure cancelled suppressed) do
      outgoing =
        Executor.run(
          %{@incoming | content: mode},
          Keyword.merge(@base_opts, factory_module: SourceFactory, status_module: ToolStepStatus)
        )

      assert outgoing.metadata.sources == ["returned.md"]
    end
  end

  test "all Executor terminal paths retain canonical facts for the same public projection" do
    for mode <- ~w(success failure cancelled suppressed) do
      outgoing =
        Executor.run(
          %{@incoming | content: mode},
          Keyword.merge(@base_opts,
            factory_module: ToolStepFactory,
            status_module: ToolStepStatus
          )
        )

      assert [
               %{"id" => "pending", "state" => "unknown"},
               %{"id" => "finished", "state" => "failed"}
             ] = ToolStep.project(outgoing.metadata.tool_calls)

      refute Map.has_key?(outgoing.metadata, :tool_steps)

      refute_receive {:public_tool_snapshot, [%{"state" => "unknown"}, %{"state" => "failed"}]}

      if mode == "suppressed" do
        assert outgoing.metadata.error
        refute outgoing.metadata[:suppressed]
      end
    end
  end

  test "no-tool and pre-stream error results carry an empty canonical collection" do
    assert Executor.run(@incoming, @base_opts).metadata.tool_calls == []
    opts = Keyword.put(@base_opts, :server_manager_module, MissingRuntimeServerManager)
    assert Executor.run(@incoming, opts).metadata.tool_calls == []
  end

  test "resolves a confidential request-local stream policy without moving status delivery" do
    opts = Keyword.merge(@base_opts, node_router: PolicyRouter, status_module: CoverageStubStatus)

    for _request <- 1..2 do
      assert Executor.run(@incoming, opts).body == "stubbed answer"
      assert_receive {:resolved_stream_policy, routing, actor, event_opts}
      assert routing == @incoming.routing_context
      assert actor == %{kind: :anonymous, subject: "executor-test"}
      assert event_opts[:confidential]
      refute_receive {:resolved_stream_policy, _, _, _}
      assert_receive {:coverage_status, _, :answering, "Formulating your answer…", PolicyRouter}
    end
  end

  test "exact connector policy controls partial publication, not traces or answering status" do
    opts =
      Keyword.merge(@base_opts,
        node_router: PolicyRouter,
        status_module: ToolStepStatus,
        factory_module: PublishedAnswerFactory
      )

    for {id, published?} <- [{1, true}, {2, false}, {1, true}] do
      incoming = put_in(@incoming.routing_context.channel_config_id, id)
      outgoing = Executor.run(incoming, opts)
      assert [%{"type" => "content"}] = outgoing.metadata.trace

      if published? do
        assert_receive {:public_tool_snapshot, []}
        assert outgoing.metadata.suppressed
      else
        refute_receive {:public_tool_snapshot, _}
        assert outgoing.metadata.error
        refute outgoing.metadata[:suppressed]
      end
    end
  end

  test "a managed policy exception fails closed without interrupting the answer trace" do
    assert_managed_policy_failure(:raise)
  end

  test "a managed policy exit fails closed without interrupting the answer trace" do
    assert_managed_policy_failure(:exit)
  end

  property "malformed managed policy booleans fail closed" do
    check all(
            field <- member_of(["enabled", "throttle_enabled"]),
            invalid_value <- one_of([integer(-10..10), member_of([nil, "true", "false"])]),
            max_runs: 12
          ) do
      assert_managed_policy_failure({:invalid, field, invalid_value})
    end
  end

  defp assert_managed_policy_failure(behavior) do
    incoming = %{
      @incoming
      | metadata: Map.put(@incoming.metadata, :status_message_id, "placeholder")
    }

    Process.put(:managed_policy_failure, behavior)

    try do
      outgoing =
        Executor.run(
          incoming,
          Keyword.merge(@base_opts,
            node_router: ManagedPolicyFailureRouter,
            status_module: ToolStepStatus,
            factory_module: PublishedAnswerFactory
          )
        )

      assert_receive {:managed_policy_resolution, %{kind: :anonymous, subject: "executor-test"},
                      routing_context, opts}

      assert routing_context == incoming.routing_context
      assert opts[:confidential]
      assert outgoing.metadata.error
      refute outgoing.metadata[:suppressed]
      assert [%{"type" => "content"}] = outgoing.metadata.trace
      refute outgoing.body =~ "An answer long enough to publish"
      refute_received {:public_tool_snapshot, _}
    after
      Process.delete(:managed_policy_failure)
    end
  end

  test "native failure retains the started assistant identity from the partial stream" do
    outgoing =
      Executor.run(
        @incoming,
        Keyword.merge(@base_opts,
          factory_module: NativeFailureFactory,
          status_module: NativeStartStatus,
          notify_execution_lifecycle: true
        )
      )

    assert outgoing.metadata.error == true
    assert outgoing.metadata.status_message_id == "native-assistant"
  end

  test "failed streams deliver buffered answer content through the existing terminal channel path" do
    for scenario <- ["tail", "tail-with-reasoning"] do
      incoming = %{
        @incoming
        | content: scenario,
          metadata: %{request_id: "partial-root", assistant_message_id: "partial-answer"}
      }

      outgoing =
        Executor.run(
          incoming,
          Keyword.merge(@base_opts,
            factory_module: PartialFailureFactory,
            node_router: PartialDeliveryRouter
          )
        )

      assert outgoing.body == "An answer long enough to publish. The remaining answer."
      assert outgoing.metadata.suppressed
      refute outgoing.metadata.error
      assert [%{"type" => "content"} | _] = outgoing.metadata.trace
      assert outgoing.metadata.request_id == "partial-root"
      assert outgoing.metadata.assistant_message_id == "partial-answer"

      assert_receive {:partial_publication,
                      %{
                        body: "An answer long enough to publish.",
                        metadata: %{update_intent: :stream_delta}
                      }}

      refute_receive {:partial_publication, %{metadata: %{update_intent: :stream_delta}}}

      event =
        Zaq.Event.new(outgoing, :channels,
          opts: [action: :deliver_outgoing, bridge_module: PartialDeliveryBridge]
        )

      delivered = ChannelsApi.handle_event(event, :deliver_outgoing, nil)
      assert delivered.response == {:ok, %{}}
      assert_receive {:terminal_publication, published}
      assert published.body == outgoing.body
      assert published.metadata.assistant_message_id == "partial-answer"
      assert published.metadata.request_id == "partial-root"
      refute Map.has_key?(outgoing.metadata, :pending_answer)
    end
  end

  test "published whitespace and reasoning cannot suppress a terminal failure" do
    for scenario <- ["whitespace", "reasoning-only"] do
      outgoing =
        Executor.run(
          %{@incoming | content: scenario, metadata: %{status_message_id: "placeholder"}},
          Keyword.merge(@base_opts,
            factory_module: PartialFailureFactory,
            node_router: PartialDeliveryRouter
          )
        )

      assert outgoing.metadata.error
      refute outgoing.metadata[:suppressed]
      assert outgoing.body =~ "something went wrong"
    end
  end

  test "disabled answer publication retains failure evidence without delivering a partial answer" do
    incoming = %{
      @incoming
      | content: "tail",
        metadata: %{status_message_id: "placeholder"},
        routing_context: %{@incoming.routing_context | channel_config_id: 2}
    }

    outgoing =
      Executor.run(
        incoming,
        Keyword.merge(@base_opts,
          factory_module: PartialFailureFactory,
          node_router: PolicyRouter
        )
      )

    assert outgoing.metadata.error
    refute outgoing.metadata[:suppressed]
    assert outgoing.body =~ "something went wrong"
    assert [%{"type" => "content"}] = outgoing.metadata.trace
    refute Map.has_key?(outgoing.metadata, :pending_answer)
  end

  test "a missing runtime returns an execution error before asking the factory" do
    outgoing =
      Executor.run(
        @incoming,
        Keyword.merge(@base_opts,
          server_manager_module: MissingRuntimeServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus
        )
      )

    assert outgoing.metadata.error == true
    assert outgoing.metadata.reason =~ "runtime_unavailable"
    refute_received {:coverage_ask, _, _, _}
    refute_received {:coverage_status, _, _, _, _}
  end

  test "invalid raw event and incoming declarations fail before lifecycle or ask" do
    for actor <- [
          nil,
          %{},
          %{person: %{id: 1}, person_id: 2},
          %{"person" => %{id: 2}, person: %{id: 1}}
        ] do
      opts =
        Keyword.put(@base_opts, :event, %Zaq.Event{request: nil, next_hop: nil, actor: actor})

      outgoing = Executor.run(@incoming, opts)
      assert outgoing.metadata.error
      refute_received {:ensure_server, _, _, _}
    end

    incoming = %{@incoming | person: %{"id" => 2, id: 1}}
    outgoing = Executor.run(incoming, Keyword.delete(@base_opts, :event))
    assert outgoing.metadata.error
    refute_received {:ensure_server, _, _, _}
  end

  test "uses the explicit conversation binding for runtime identity and history" do
    conversation_id = Ecto.UUID.generate()
    user_message_id = Ecto.UUID.generate()

    outgoing =
      Executor.run(
        @incoming,
        Keyword.put(@base_opts, :conversation_binding, %{
          conversation_id: conversation_id,
          user_message_id: user_message_id
        })
      )

    refute outgoing.metadata.error
    expected_server_id = "Stub Agent:conversation:#{conversation_id}"
    assert_received {:ensure_server, _, ^expected_server_id, nil}
    assert_received {:history_binding, %{conversation_id: ^conversation_id}}
  end

  test "uses a string-key conversation binding for runtime identity and history" do
    conversation_id = Ecto.UUID.generate()

    outgoing =
      Executor.run(
        @incoming,
        Keyword.put(@base_opts, :conversation_binding, %{"conversation_id" => conversation_id})
      )

    refute outgoing.metadata.error
    assert_received {:ensure_server, _, server_id, nil}
    assert server_id == "Stub Agent:conversation:#{conversation_id}"
    assert_received {:history_binding, %{conversation_id: ^conversation_id}}
  end

  property "event actor identity wins over incoming and is shared by scope and tool context" do
    check all(id <- integer(), name <- string(:alphanumeric, max_length: 15), max_runs: 20) do
      actor = %{person: %{id: id, full_name: name, team_ids: []}}
      incoming = %{@incoming | person: %{id: 999}}
      Process.put(:coverage_status_result, %{@incoming | person: %{id: 123}})

      outgoing =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          event: %Zaq.Event{request: nil, next_hop: nil, actor: actor}
        )

      refute outgoing.metadata.error
      assert_received {:ensured_actor, ^actor}
      assert_received {:coverage_ensure_server, _, scope, nil}
      assert scope == "Stub Agent:scope:bo:person:#{id}"
      assert_received {:coverage_ask, _, _, %{actor: ^actor}}
    end
  end

  describe "derive_scope/1" do
    test "returns bo conversation scope when metadata.conversation_id is set on :web provider" do
      incoming = %{@base_incoming | provider: :web, metadata: %{conversation_id: "conv-42"}}
      assert Executor.derive_scope(incoming) == "scope:bo:conv:conv-42"
    end

    test "conversation_id takes priority over person for :web provider" do
      incoming = %{
        @base_incoming
        | provider: :web,
          person: %{id: 7},
          metadata: %{conversation_id: "conv-99"}
      }

      assert Executor.derive_scope(incoming) == "scope:bo:conv:conv-99"
    end

    test "ignores conversation_id for non-web providers (falls through to person)" do
      incoming = %{
        @base_incoming
        | provider: :mattermost,
          person: %{id: 3},
          metadata: %{conversation_id: "conv-1"}
      }

      assert Executor.derive_scope(incoming) == "scope:mattermost:person:3"
    end

    test "empty conversation_id falls through to person for :web" do
      incoming = %{
        @base_incoming
        | provider: :web,
          person: %{id: 5},
          metadata: %{conversation_id: ""}
      }

      assert Executor.derive_scope(incoming) == "scope:bo:person:5"
    end

    test "includes channel and person" do
      assert Executor.derive_scope(%{@base_incoming | person: %{id: 42}}) ==
               "scope:bo:person:42"
    end

    test "normalizes mattermost provider" do
      assert Executor.derive_scope(%{@base_incoming | person: %{id: 2}, provider: :mattermost}) ==
               "scope:mattermost:person:2"
    end

    test "encodes colon-containing providers without losing the canonical value" do
      assert Executor.derive_scope(%{@base_incoming | person: %{id: 5}, provider: :"email:imap"}) ==
               "scope:email%3Aimap:person:5"

      assert Executor.derive_scope(%{@base_incoming | person: %{id: 5}, provider: "email:imap"}) ==
               "scope:email%3Aimap:person:5"
    end

    test "keeps email:imap distinct from email_imap in serialized scopes" do
      assert Executor.derive_scope(%{@base_incoming | person: %{id: 5}, provider: :"email:imap"}) ==
               "scope:email%3Aimap:person:5"

      assert Executor.derive_scope(%{@base_incoming | person: %{id: 5}, provider: :email_imap}) ==
               "scope:email_imap:person:5"
    end

    test "falls back to bo:<session_id> when person is nil" do
      incoming = %{@base_incoming | person: nil, metadata: %{session_id: "sess-abc"}}
      assert Executor.derive_scope(incoming) == "bo:session:sess-abc"
    end

    test "returns 'anonymous' when both are absent" do
      incoming = %{@base_incoming | person: nil, metadata: %{}}
      assert Executor.derive_scope(incoming) == "anonymous"
    end

    test "metadata.run_id derives workflow:run:<id> and overrides person scope" do
      incoming = %{
        @base_incoming
        | person: %{id: 7},
          metadata: %{run_id: "abc"}
      }

      assert Executor.derive_scope(incoming) == "workflow:run:abc"
    end

    test "metadata.run_id + step_index derives workflow:run:<id>:step:<index>" do
      incoming = %{
        @base_incoming
        | person: %{id: 7},
          metadata: %{run_id: "abc", step_index: 2}
      }

      assert Executor.derive_scope(incoming) == "workflow:run:abc:step:2"
    end

    test "step_index 0 still derives a per-step scope" do
      incoming = %{@base_incoming | metadata: %{run_id: "abc", step_index: 0}}

      assert Executor.derive_scope(incoming) == "workflow:run:abc:step:0"
    end

    test "non-integer step_index falls back to the per-run scope" do
      incoming = %{@base_incoming | metadata: %{run_id: "abc", step_index: "2"}}

      assert Executor.derive_scope(incoming) == "workflow:run:abc"
    end

    test "metadata.run_id overrides conversation scope on :web" do
      incoming = %{
        @base_incoming
        | provider: :web,
          metadata: %{conversation_id: "conv-1", run_id: "xyz"}
      }

      assert Executor.derive_scope(incoming) == "workflow:run:xyz"
    end

    test "empty run_id falls through to person scope" do
      incoming = %{
        @base_incoming
        | person: %{id: 5},
          metadata: %{run_id: ""}
      }

      assert Executor.derive_scope(incoming) == "scope:bo:person:5"
    end

    test "metadata.execution_scope is ignored (no scope backdoor)" do
      incoming = %{
        @base_incoming
        | person: %{id: 5},
          metadata: %{execution_scope: "workflow:run:injected"}
      }

      assert Executor.derive_scope(incoming) == "scope:bo:person:5"
    end
  end

  describe "run/2 — configured agent selection" do
    defmodule StubSMAnswering do
      alias Zaq.Agent.ExecutorTest

      def ensure_server(_agent, server_id, _context, opts) do
        _actor = Keyword.fetch!(opts, :actor)
        send(self(), {:ensure_server, server_id})
        {:ok, ExecutorTest.start_runtime()}
      end
    end

    defmodule StubFactoryAnswering do
      def ask_with_config(_server_id, _query, _agent, _opts \\ []),
        do: {:ok, %{request: make_ref(), events: [completed_event("hi")]}}

      def runtime_config(_agent), do: {:ok, %{system_prompt: "", tools: [], llm_opts: []}}

      defp completed_event(result) do
        %{kind: :request_completed, at_ms: 10, data: %{result: result}}
      end
    end

    defmodule StubFactoryWithUsage do
      def ask_with_config(_server_id, _query, _agent, _opts \\ []) do
        {:ok,
         %{
           request: make_ref(),
           events: [
             %{
               kind: :request_completed,
               at_ms: 10,
               data: %{
                 result: "the answer",
                 usage: %{input_tokens: 50, output_tokens: 25, total_tokens: 75}
               }
             }
           ]
         }}
      end

      def runtime_config(_agent), do: {:ok, %{system_prompt: "", tools: [], llm_opts: []}}
    end

    test "routes through the selected configured agent, scoped per person and channel" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 5}}

      result =
        Executor.run(incoming,
          agent_id: 77,
          agent_module: StubAgent,
          factory_module: StubFactoryAnswering,
          server_manager_module: StubSMAnswering,
          node_router: StubNodeRouter
        )

      assert %Zaq.Engine.Messages.Outgoing{} = result
      assert_received {:ensure_server, "Stub Agent:scope:bo:person:5"}
    end

    test "uses 'anonymous' scope when person and session_id are absent" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: nil}

      Executor.run(incoming,
        event: %Zaq.Event{
          request: nil,
          next_hop: nil,
          actor: %{kind: :anonymous, subject: "answering-test"}
        },
        agent_id: 77,
        agent_module: StubAgent,
        factory_module: StubFactoryAnswering,
        server_manager_module: StubSMAnswering,
        node_router: StubNodeRouter
      )

      assert_received {:ensure_server, "Stub Agent:anonymous"}
    end

    test "propagates answer text and token counts into Outgoing metadata" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 7}}

      result =
        Executor.run(incoming,
          agent_id: 77,
          agent_module: StubAgent,
          factory_module: StubFactoryWithUsage,
          server_manager_module: StubSMAnswering,
          node_router: StubNodeRouter,
          scope: "bo:7"
        )

      assert %Zaq.Engine.Messages.Outgoing{} = result
      assert result.body == "the answer"
      assert result.metadata[:prompt_tokens] == 50
      assert result.metadata[:completion_tokens] == 25
      assert result.metadata[:total_tokens] == 75
      assert result.metadata[:error] == false
    end

    test "does not read prompt and completion aliases from runtime measurements" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 7}}

      Process.put(:coverage_await_result, {
        :ok,
        %{
          result: "the answer",
          usage: %{prompt_tokens: 50, completion_tokens: 25, total_tokens: 75}
        }
      })

      result =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "coverage"
        )

      assert result.metadata[:prompt_tokens] == 50
      assert result.metadata[:completion_tokens] == 25
      assert result.metadata[:total_tokens] == 75
      refute Map.has_key?(result.metadata[:measurements], "prompt_tokens")
      refute Map.has_key?(result.metadata[:measurements], "completion_tokens")
    end

    test "nil confidence from stub does not appear as 0.0 in metadata" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 8}}

      result =
        Executor.run(incoming,
          agent_id: 77,
          agent_module: StubAgent,
          factory_module: StubFactoryWithUsage,
          server_manager_module: StubSMAnswering,
          node_router: StubNodeRouter,
          scope: "bo:8"
        )

      # nil confidence (no logprobs) must NOT be coerced to 0.0 —
      # 0.0 is the explicit no-answer sentinel used by the history guard.
      assert is_nil(result.metadata[:confidence_score])
    end
  end

  describe "run/2 :scope opt" do
    test "with explicit :scope uses agent name as server id — {agent_name}:{scope}" do
      opts = Keyword.put(@base_opts, :scope, "99")

      Executor.run(@incoming, opts)

      assert_received {:ensure_server, _configured_agent, "Stub Agent:99", _context}
    end

    test "without :scope derives scope from incoming (channel:identity)" do
      # @incoming has provider: :web → "bo", no person_id → "anonymous"
      Executor.run(@incoming, @base_opts)

      assert_received {:ensure_server, _configured_agent, "Stub Agent:anonymous", _context}
    end
  end

  describe "run/2 — seeded context" do
    test "forwards opts[:context] to ensure_server" do
      context =
        AIContext.new()
        |> AIContext.append_messages([
          %{role: "user", content: "Company summary"},
          %{role: "assistant", content: "ok"}
        ])

      Executor.run(@incoming, Keyword.put(@base_opts, :context, context))

      assert_received {:ensure_server, _configured_agent, _server_id, ^context}
    end

    test "passes nil when no :context is present" do
      Executor.run(@incoming, @base_opts)

      assert_received {:ensure_server, _configured_agent, _server_id, nil}
    end
  end

  describe "coverage gaps" do
    test "malformed confidential execution admission fails closed before factory creation" do
      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: AdmissionMustNotAskFactory,
          status_module: CoverageStubStatus,
          node_router: MalformedAdmissionRouter,
          event: Keyword.fetch!(@base_opts, :event),
          conversation_binding: %{
            conversation_id: Ecto.UUID.generate(),
            user_message_id: Ecto.UUID.generate(),
            execution_id: Ecto.UUID.generate(),
            finalization_token: "finalization-token"
          }
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason =~ "history_unavailable"
      refute_received {:coverage_ensure_server, _, _, _}
      refute_received :unexpected_factory_ask
    end

    test "a direct noncanonical factory busy rejection is surfaced without stopping its runtime" do
      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: DirectBusyFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          event: Keyword.fetch!(@base_opts, :event)
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason == ":agent_execution_failed"
      assert_received {:direct_busy_factory_called, runtime}
      assert Process.alive?(runtime)
      refute_received {:stopped_failed_runtime, _, _, _}
    end

    test "a via name lookup exception returns a graceful runtime error" do
      outgoing =
        Executor.run(
          @incoming,
          Keyword.merge(@base_opts,
            server_manager_module: MalformedViaServerManager,
            factory_module: CoverageStubFactory,
            status_module: CoverageStubStatus
          )
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason =~ "runtime_unavailable"
      refute_received {:coverage_ask, _, _, _}
    end

    test "a via name lookup exit returns a graceful runtime error" do
      outgoing =
        Executor.run(
          @incoming,
          Keyword.merge(@base_opts,
            server_manager_module: ExitingViaServerManager,
            factory_module: CoverageStubFactory,
            status_module: CoverageStubStatus
          )
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason =~ "runtime_unavailable"
      refute_received {:coverage_ask, _, _, _}
    end

    test "credential dependency exits do not escape stream error handling" do
      Process.put(:coverage_await_result, {
        :error,
        %ReqLLM.Error.API.Request{reason: "invalid", status: 401}
      })

      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CredentialDependencyExitServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          event: Keyword.fetch!(@base_opts, :event)
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason == ":provider_authentication_failed"
      assert_received {:credential_dependency_exit_server, server_id}
      assert_received {:credential_dependency_exit_lookup, ^server_id}
    end

    test "a stop_server_if_current exit does not replace the handled stream error" do
      Process.put(:coverage_await_result, {:error, :stream_broke})

      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: StopExitServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          event: Keyword.fetch!(@base_opts, :event)
        )

      assert outgoing.metadata.error
      assert outgoing.metadata.reason == ":stream_broke"
      assert_received {:stop_exit_server, server_id}
      assert_received {:stop_exit_attempt, ^server_id, runtime_pid}
      assert is_pid(runtime_pid)
    end

    test "a reusable busy failure leaves the supervised runtime untouched" do
      Process.put(:coverage_await_result, {:error, {:rejected, :busy}})

      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: StubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          event: Keyword.fetch!(@base_opts, :event)
        )

      assert outgoing.metadata.error
      refute_received {:stopped_failed_runtime, _, _, _}
    end

    test "unknown measurement keys are ignored without creating atoms" do
      unknown_key = "executor_measurement_unknown_#{System.unique_integer([:positive])}"
      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_key) end

      Process.put(:coverage_await_result, {
        :ok,
        %{result: "measurement answer", measurements: %{unknown_key => 1}}
      })

      outgoing =
        Executor.run(@incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "measurement-coverage",
          event: Keyword.fetch!(@base_opts, :event)
        )

      assert outgoing.body == "measurement answer"
      assert outgoing.metadata.error == false
      assert is_nil(outgoing.metadata[:prompt_tokens])
      assert is_nil(outgoing.metadata[:completion_tokens])
      assert is_nil(outgoing.metadata[:total_tokens])
      refute Map.has_key?(outgoing.metadata[:measurements], unknown_key)
      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_key) end
    end

    test "derive_scope supports binary provider normalization" do
      incoming = %Incoming{
        content: "hello",
        channel_id: "c1",
        provider: "email:imap",
        person: %{id: 5}
      }

      assert Executor.derive_scope(incoming) == "scope:email%3Aimap:person:5"
    end

    test "system_prompt override replaces configured_agent.job when non-empty binary" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 9}}

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        system_prompt: "temporary job override"
      )

      assert_received {:coverage_ask, _content, configured_agent, _tool_context}
      assert configured_agent.job == "temporary job override"
      assert configured_agent.name == "Stub Agent"
    end

    test "extract_metrics reads string-key usage and nested string result" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 11}}

      Process.put(
        :coverage_await_result,
        {:ok,
         %{
           "result" => %{
             "usage" => %{
               "prompt_tokens" => 11,
               "completion_tokens" => 22,
               "total_tokens" => 33
             }
           }
         }}
      )

      outgoing =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "coverage"
        )

      assert outgoing.metadata[:prompt_tokens] == 11
      assert outgoing.metadata[:completion_tokens] == 22
      assert outgoing.metadata[:total_tokens] == 33
    end

    test "confidence telemetry emits bucket metrics for high mid and low scores" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 12}}

      for {score, _bucket} <- [
            {0.95, "qa.answer.confidence.bucket.gt_90"},
            {0.8, "qa.answer.confidence.bucket.gt_70"},
            {0.5, "qa.answer.confidence.bucket.lt_70"}
          ] do
        Process.put(
          :coverage_await_result,
          {:ok,
           %{
             result: %{logprobs: [%{logprob: :math.log(score)}]}
           }}
        )

        outgoing =
          Executor.run(incoming,
            agent_id: "stub",
            agent_module: CoverageStubAgent,
            server_manager_module: CoverageStubServerManager,
            factory_module: CoverageStubFactory,
            status_module: CoverageStubStatus,
            node_router: StubNodeRouter,
            scope: "coverage"
          )

        assert_in_delta outgoing.metadata[:confidence_score], score, 0.000001
      end
    end

    test "status fallback keeps original incoming when status module returns non-Incoming" do
      incoming = %Incoming{
        content: "hello",
        channel_id: "c1",
        provider: :web,
        person: %{id: 13},
        metadata: %{request_id: "req-13"}
      }

      Process.put(:coverage_status_result, :ok)

      outgoing =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "coverage"
        )

      assert outgoing.metadata[:error] == false
      assert_received {:coverage_ask, _content, _configured_agent, tool_context}
      assert tool_context.incoming == incoming
    end

    test "tool_context carries the scoped config to nested agent tools" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 21}}
      config = Zaq.TestSupport.AgentConfig

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        config: config
      )

      assert_received {:coverage_ask, _, _, %{config: ^config}}
    end

    test "tool_context carries the event actor when an :event opt is given" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 21}}
      actor = %{id: "u1", name: "alice", provider: :web, person: %{id: 21}}
      event = Zaq.Event.new(incoming, :agent, actor: actor)

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: "coverage",
        event: event
      )

      assert_received {:coverage_ask, _content, _configured_agent, tool_context}

      assert tool_context.actor ==
               Map.update!(actor, :person, &Map.merge(%{full_name: nil, team_ids: []}, &1))

      assert_received {:ensured_actor, ensured_actor}
      assert ensured_actor == tool_context.actor
    end

    test "tool_context actor falls back to incoming person without an :event opt" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 22}}

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: "coverage"
      )

      assert_received {:coverage_ask, _content, _configured_agent, tool_context}
      assert tool_context.actor.person.id == 22
    end

    test "error telemetry classifies tuple and struct reasons" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 14}}

      for {reason, expected_public_reason} <- [
            {{:timeout, 5000}, ":timeout"},
            {%RuntimeError{message: "boom"}, ":agent_execution_failed"}
          ] do
        Process.put(:coverage_await_result, {:error, reason})

        outgoing =
          Executor.run(incoming,
            agent_id: "stub",
            agent_module: CoverageStubAgent,
            server_manager_module: CoverageStubServerManager,
            factory_module: CoverageStubFactory,
            status_module: CoverageStubStatus,
            node_router: StubNodeRouter,
            scope: "coverage"
          )

        assert outgoing.metadata[:error] == true
        assert outgoing.metadata[:reason] == expected_public_reason
        refute outgoing.metadata[:reason] =~ "5000"
        refute outgoing.metadata[:reason] =~ "boom"
      end
    end

    test "provider authentication recovery uses the derived Person runtime scope" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 14}}

      Process.put(
        :coverage_await_result,
        {:error, %ReqLLM.Error.API.Request{reason: "invalid", status: 401}}
      )

      outgoing =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CredentialOwnerServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter
        )

      expected_server_id = "Stub Agent:scope:bo:person:14"
      assert_received {:credential_dependency_lookup, ^expected_server_id}
      assert outgoing.metadata.error_recovery == :personal_credentials
      assert outgoing.metadata.answer =~ "People portal"
    end

    test "surfaces context-window transformer failures as actionable user errors" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 14}}

      Process.put(
        :coverage_await_result,
        {:error, {:request_transformer, {:context_window_exceeded, :mandatory_payload_too_large}}}
      )

      outgoing =
        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "coverage"
        )

      assert outgoing.metadata[:error] == true
      assert outgoing.metadata[:error_type] == :context_window_exceeded

      assert outgoing.body ==
               "This request exceeds the selected model's context window. Shorten the request or ask an administrator to increase the agent's Model Context Window setting."
    end

    test "non-binary question bypasses timestamp prefixing" do
      incoming = %Incoming{content: "hello", channel_id: "c1", provider: :web, person: %{id: 15}}

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: "coverage",
        question: {:raw_question, "keep as-is"}
      )

      assert_received {:coverage_ask, {:raw_question, "keep as-is"}, _configured_agent,
                       _tool_context}
    end

    test "non-persisted input uses resolved directory data and only its trusted source time" do
      for source_time <- [nil, ~U[2026-01-02 03:04:05Z]] do
        incoming =
          Incoming.new(%{
            content: "Body",
            channel_id: "c1",
            provider: :web,
            author_name: "Unverified channel name",
            person: %{id: 15, full_name: "Directory name"},
            routing_context: %{provider_sent_at: source_time}
          })

        Executor.run(incoming,
          agent_id: "stub",
          agent_module: CoverageStubAgent,
          server_manager_module: CoverageStubServerManager,
          factory_module: CoverageStubFactory,
          status_module: CoverageStubStatus,
          node_router: StubNodeRouter,
          scope: "coverage"
        )

        assert_received {:coverage_ask, question, _configured_agent, _tool_context}

        expected_time = if source_time, do: "; sent 2026-01-02 03:04:05Z", else: ""

        assert question ==
                 "Body\n\n[Input context: \"Directory name\"; person 15#{expected_time}]"
      end
    end

    test "WhatsApp thread identity and message body reach the executor" do
      incoming =
        JidoChatBridge.to_internal(
          %Jido.Chat.Incoming{
            text: "@bot Explain this",
            external_room_id: "group@g.us",
            external_thread_id: "original",
            external_reply_to_id: "original"
          },
          %{provider: :whatsapp, id: 42}
        )

      incoming = %{incoming | person: %{id: 15}}

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: "coverage"
      )

      assert_received {:coverage_ask, question, _configured_agent, context}
      assert question == "@bot Explain this\n\n[Input context: \"Unknown author\"; person 15]"
      assert context.incoming.content == "@bot Explain this"
      assert context.incoming.thread_id == "original"
    end

    test "current attachment descriptors are visible to the model without runtime fields" do
      incoming = %Incoming{
        content: "",
        channel_id: "c1",
        provider: :mattermost,
        person: %{id: 15},
        attachments: [
          %Record{
            id: "file-1",
            kind: :file,
            name: "photo.png",
            mime_type: "image/png",
            attributes: %{
              "source_type" => "communication_media",
              "provider" => "mattermost",
              "source_id" => "file-1"
            },
            raw: %{secret: true},
            materialization_handle: "signed-handle"
          }
        ]
      }

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: CoverageStubServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: "coverage"
      )

      assert_received {:coverage_ask, question, _configured_agent, _tool_context}
      assert question =~ "Attachments:"
      assert question =~ "photo.png"
      assert question =~ "materialization_handle"
      refute question =~ "secret"
    end

    test "current attachment aliases use the logical server scope returned to tool callbacks" do
      scope = "coverage-#{System.unique_integer([:positive])}"
      logical_server_id = "Stub Agent:#{scope}"
      handle = "signed-handle-#{System.unique_integer([:positive])}"
      OpaqueAliases.clear_scope(logical_server_id)
      on_exit(fn -> OpaqueAliases.clear_scope(logical_server_id) end)

      incoming = %Incoming{
        content: "inspect this",
        channel_id: "c1",
        provider: :mattermost,
        person: %{id: 15},
        attachments: [
          %Record{
            id: "file-1",
            kind: :file,
            name: "photo.png",
            mime_type: "image/png",
            materialization_handle: handle
          }
        ]
      }

      Executor.run(incoming,
        agent_id: "stub",
        agent_module: CoverageStubAgent,
        server_manager_module: ViaTupleServerManager,
        factory_module: CoverageStubFactory,
        status_module: CoverageStubStatus,
        node_router: StubNodeRouter,
        scope: scope
      )

      assert_received {:coverage_ask, question, _configured_agent, _tool_context}
      assert [alias] = Regex.run(~r/mat_[A-Za-z0-9_-]+/, question)
      refute question =~ handle

      tool_call = %{
        id: "call-1",
        name: "current_attachment",
        arguments: %{materialization_handle: alias},
        action_module: CurrentAttachmentAction
      }

      assert {:ok, expanded} =
               Factory.before_tool_call(tool_call, %{
                 opaque_alias_scope: logical_server_id
               })

      assert expanded.arguments.materialization_handle == handle

      OpaqueAliases.clear_scope(logical_server_id)

      assert {:reject, %{type: :unknown_opaque_alias, retryable?: true, details: %{}}} =
               Factory.before_tool_call(tool_call, %{
                 opaque_alias_scope: logical_server_id
               })
    end
  end
end
