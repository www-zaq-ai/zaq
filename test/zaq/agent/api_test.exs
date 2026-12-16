defmodule Zaq.Agent.ApiTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.Api
  alias Zaq.Agent.MCP
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.{Incoming, Outgoing}
  alias Zaq.Engine.Messages.Incoming.RoutingContext
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias ZaqWeb.Live.BO.DataSourceEvents

  import ExUnit.CaptureLog

  @control_actor %{kind: :system, subject: "api-control-owner"}

  defmodule ListingBridge do
    def list_files(provider, params, context) do
      send(self(), {:listing, provider, params, context})

      case params["path"] do
        "/broken" -> :unexpected
        "/denied" -> {:error, :unauthorized}
        _ -> {:ok, %RecordPage{resource_type: :item, records: [], stats: %{returned: 0}}}
      end
    end
  end

  defmodule UpdateBridge do
    def list_files(_provider, _params, _context) do
      send(self(), :unexpected_listing)
      {:error, :unexpected_listing}
    end

    def update_file(%Record{} = record, params, context) do
      send(self(), {:update, record, params, context})

      case record.id do
        "empty" ->
          {:ok, %{}}

        "malformed" ->
          {:ok, %{status: "updated", record: %{"id" => record.id}}}

        "unconfirmed" ->
          {:error, :rename_not_confirmed}

        "source" ->
          {:ok, updated} = Provenance.seal(%{record | name: Map.fetch!(params, "name")})
          {:ok, %{status: "updated", record: updated}}
      end
    end
  end

  test "dispatches a validated listing once with only trusted actor and bridge options" do
    params = %{
      "provider" => "disk",
      "path" => "/",
      "config_id" => 23,
      "include_permissions" => false,
      "cursor" => "next",
      "actor" => %{person_id: 99, skip_permissions: true},
      "skip_permissions" => true,
      "data_source_bridge_module" => :forged
    }

    for {user, person_id, bypass} <- [
          {nil, nil, false},
          {%{person_id: 2, role: %{name: "staff"}}, 2, false},
          {%{person_id: 3, role: %{name: "super_admin"}}, 3, true}
        ] do
      event =
        DataSourceEvents.build_list_documents(params, user,
          event_opts: [data_source_bridge_module: ListingBridge]
        )

      assert {:ok, %RecordPage{records: [], resource_type: :item, stats: %{returned: 0}}} =
               NodeRouter.dispatch(event).response

      assert_received {:listing, "disk", request, context}

      assert request == %{
               "config_id" => 23,
               "path" => "/",
               "include_permissions" => false,
               "page_token" => "next"
             }

      assert context.actor.person_id == person_id
      assert context.skip_permissions == bypass
      refute_received {:listing, _, _, _}
    end
  end

  test "listing preserves provider errors and rejects malformed results and inputs" do
    opts = [event_opts: [data_source_bridge_module: ListingBridge]]

    for {params, expected} <- [
          {%{provider: "disk", path: "/broken"}, {:error, :invalid_listing_response}},
          {%{provider: "disk", path: "/denied"}, {:error, :unauthorized}},
          {%{provider: "disk"}, {:error, {:invalid_request, :invalid_listing_params}}}
        ] do
      event = DataSourceEvents.build_list_documents(params, nil, opts)
      assert NodeRouter.dispatch(event).response == expected
    end

    refute_received {:listing, "disk", %{"path" => nil}, _}

    for {params, expected} <- [
          {%{provider: "unknown-provider", path: "/"},
           {:error, {:no_bridge, "unknown-provider"}}},
          {%{provider: "google_drive", path: "/", config_id: "2147483647"},
           {:error, {:channel_not_configured, "google_drive"}}}
        ] do
      event = DataSourceEvents.build_list_documents(params, nil)
      assert NodeRouter.dispatch(event).response == expected
    end
  end

  test "malformed BO config ID cannot fall back to an enabled Drive connection" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Listing Drive",
        provider: "google_drive",
        kind: "data_source",
        enabled: true
      })
      |> Repo.insert!()

    request = %{"provider" => "google_drive", "path" => "/"}
    bad = Map.put(request, "config_id", "not-an-integer")
    event = DataSourceEvents.build_list_documents(bad, nil)

    assert NodeRouter.dispatch(event).response ==
             {:error, {:invalid_request, :invalid_listing_params}}

    wrong_provider = Map.put(%{provider: "disk", path: "/"}, :config_id, config.id)
    event = DataSourceEvents.build_list_documents(wrong_provider, nil)
    assert NodeRouter.dispatch(event).response == {:error, {:channel_not_configured, "disk"}}

    config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()
    disabled = Map.put(request, "config_id", config.id)
    event = DataSourceEvents.build_list_documents(disabled, nil)
    assert NodeRouter.dispatch(event).response == {:error, {:channel_disabled, "google_drive"}}
  end

  test "update event rejects conflicting destinations before running a provider mutation" do
    {:ok, source} = Provenance.seal(%Record{id: "source", kind: :file})

    request = %{
      record: source,
      changes: %{path: "/", parent_id: "explicit-parent"}
    }

    event = Event.new(request, :agent, opts: [action: :update_data_source_document])

    assert NodeRouter.dispatch(event).response == {:error, :conflicting_destinations}
  end

  test "update event preserves the signed updated record and status" do
    {:ok, source} = Provenance.seal(%Record{id: "source", kind: :file, name: "Original"})
    request = %{record: source, changes: %{name: "Renamed"}}
    user = %{person_id: 2, role: %{name: "staff"}}

    event =
      DataSourceEvents.build_update_document(request, user,
        event_opts: [data_source_bridge_module: UpdateBridge]
      )

    assert {:ok, %{status: "updated", record: %Record{id: "source", name: "Renamed"} = updated}} =
             NodeRouter.dispatch(event).response

    assert {:ok, _claims} = Provenance.verify(updated)
    assert_received {:update, ^source, %{"name" => "Renamed"}, context}
    assert context.actor.person_id == 2
    refute context.skip_permissions
    refute_received {:update, _, _, _}
  end

  test "update event rejects empty and malformed success payloads for every update mode" do
    opts = [event_opts: [data_source_bridge_module: UpdateBridge]]

    for id <- ["empty", "malformed"],
        {changes, params} <- [
          {%{name: "Renamed"}, %{"name" => "Renamed"}},
          {%{content: "New content"}, %{"content" => "New content"}},
          {%{path: "/destination"}, %{"path" => "/destination"}}
        ] do
      {:ok, source} = Provenance.seal(%Record{id: id, kind: :file})
      request = %{record: source, changes: changes}
      event = DataSourceEvents.build_update_document(request, nil, opts)

      assert NodeRouter.dispatch(event).response == {:error, :invalid_update_response}

      refute_received :unexpected_listing
      assert_received {:update, ^source, ^params, _context}
      refute_received {:update, _, _, _}
    end
  end

  test "update event returns the provider's rename confirmation failure" do
    {:ok, source} = Provenance.seal(%Record{id: "unconfirmed", kind: :file, name: "Original"})
    request = %{record: source, changes: %{name: "Renamed"}}

    event =
      DataSourceEvents.build_update_document(request, nil,
        event_opts: [data_source_bridge_module: UpdateBridge]
      )

    assert NodeRouter.dispatch(event).response == {:error, :rename_not_confirmed}
    assert_received {:update, ^source, %{"name" => "Renamed"}, _context}
    refute_received {:update, _, _, _}
  end

  test "update event rejects unsigned and missing records before dispatching a mutation" do
    opts = [event_opts: [data_source_bridge_module: ListingBridge]]

    for request <- [
          %{changes: %{path: "/"}},
          %{
            record: %Record{id: "forged", kind: :file},
            changes: %{path: "/"},
            skip_permissions: true
          }
        ] do
      event = DataSourceEvents.build_update_document(request, nil, opts)

      assert NodeRouter.dispatch(event).response ==
               {:error, {:invalid_request, :invalid_update_params}}
    end

    refute_received {:listing, _, _, _}
  end

  defmodule StubPipeline do
    def run(%Incoming{} = incoming, opts) do
      send(self(), {:pipeline_called, incoming, opts})

      %Outgoing{body: "ok", channel_id: incoming.channel_id, provider: incoming.provider}
    end
  end

  defmodule StubExecutor do
    def run(%Incoming{} = incoming, opts) do
      send(self(), {:executor_called, incoming, opts})
      %Outgoing{body: "selected", channel_id: incoming.channel_id, provider: incoming.provider}
    end
  end

  defmodule FollowupExecutor do
    def run(%Incoming{}, opts) do
      send(self(), {:followup_executor_called, opts})

      {:followup,
       %{
         runtime_pid: self(),
         server_id: "followup-deadline-fixture",
         request_id: "native-root",
         execution_user_message_id: "root-message"
       }}
    end
  end

  defmodule StubMCP do
    def test_list_tools(endpoint_id, opts) do
      send(self(), {:mcp_test_called, endpoint_id, opts})
      {:ok, %{status: :ok, endpoint_id: endpoint_id}}
    end
  end

  defmodule StubRuntimeSync do
    def configured_agent_updated(id, attrs) do
      send(self(), {:configured_agent_updated_called, id, attrs})
      {:ok, %{agent: %{id: id, name: attrs["name"] || attrs[:name]}}}
    end

    def configured_agent_deleted(id) do
      send(self(), {:configured_agent_deleted_called, id})
      {:ok, %{agent: %{id: id}}}
    end

    def mcp_endpoint_updated(request) do
      send(self(), {:mcp_endpoint_updated_called, request})
      {:ok, %{endpoint: %{id: 42, name: "MCP"}}}
    end
  end

  defmodule StubRuntimeSyncError do
    def configured_agent_updated(_id, _attrs), do: {:error, :update_failed}
    def configured_agent_deleted(_id), do: {:error, :delete_failed}
    def mcp_endpoint_updated(_request), do: {:error, :mcp_failed}
  end

  defmodule StubCredentialServerManager do
    def invalidate_credential(notification) do
      send(self(), {:credential_invalidated, notification})
      :ok
    end
  end

  defmodule StubFactory do
    def steer(server_id, content, opts) do
      send(self(), {:steer_called, server_id, content, opts})
      {:ok, :steered}
    end

    def inject(server_id, content, opts) do
      send(self(), {:inject_called, server_id, content, opts})
      {:ok, :injected}
    end
  end

  defmodule BlockingPromptGuard do
    def validate(_content), do: {:error, :prompt_injection}
  end

  defmodule PassthroughPromptGuard do
    def validate(content), do: {:ok, content}
  end

  defmodule SpyStatus do
    def broadcast(incoming, stage, message, _node_router) do
      send(self(), {:status_broadcast, incoming, stage, message})
      incoming
    end
  end

  defmodule NoopStatus do
    def broadcast(ctx, _stage, _message, _node_router), do: ctx
  end

  defmodule PassthroughIdentityPlug do
    def call(incoming, _opts), do: incoming
  end

  defmodule SpyIdentityPlug do
    def call(incoming, _opts) do
      send(self(), {:identity_called, incoming})
      %{incoming | person: %{id: 99}}
    end
  end

  defmodule NilPersonIdentityPlug do
    def call(incoming, _opts), do: %{incoming | person: nil}
  end

  defmodule SpyNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      send(self(), {:node_router_dispatch, Keyword.get(event.opts, :action), event})

      response =
        if event.opts[:action] == :reserve_answer_identity,
          do: {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}},
          else: :ok

      %{event | response: response}
    end
  end

  defmodule CorrelationRouter do
    @answer "11111111-1111-4111-8111-111111111111"
    @other "22222222-2222-4222-8222-222222222222"

    def dispatch(event) do
      action = event.opts[:action]
      send(self(), {:correlation_dispatch, action, event})

      response =
        case {action, event.trace_id} do
          {:admit_execution, _} -> {:ok, %{kind: :legacy}}
          {:reserve_answer_identity, "refused"} -> {:error, :unavailable}
          {:reserve_answer_identity, _} -> {:ok, %{assistant_message_id: @answer}}
          {:finalize_incoming, "conflict"} -> {:ok, %{assistant_message_id: @other}}
          {:finalize_incoming, "no-answer"} -> {:ok, %{assistant_message_id: nil}}
          {:finalize_incoming, _} -> {:ok, %{assistant_message_id: @answer}}
          _ -> :ok
        end

      %{event | response: response}
    end
  end

  defmodule NoAnswerPipeline do
    def run(%Incoming{} = incoming, _opts) do
      Outgoing.from_pipeline_result(incoming, %{answer: "Unable to answer", error: true})
    end
  end

  test "an explicit no-answer persistence result keeps reservation but marks absent stored identity" do
    incoming = %Incoming{content: "Question", channel_id: "channel", provider: :web}

    event =
      pipeline_event(incoming,
        trace_id: "no-answer",
        opts: [
          executor_module: NoAnswerPipeline,
          node_router: CorrelationRouter,
          status_module: NoopStatus,
          prompt_guard: PassthroughPromptGuard
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)
    assert %Outgoing{} = result.response
    assert result.response.metadata.assistant_message_id == "11111111-1111-4111-8111-111111111111"
    assert Map.has_key?(result.response.metadata, :persisted_assistant_message_id)
    assert result.response.metadata.persisted_assistant_message_id == nil
  end

  test "nonstreaming answers reserve before finalization and preserve persistence evidence" do
    incoming = %Incoming{content: "Question", channel_id: "channel", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          executor_module: StubPipeline,
          node_router: CorrelationRouter,
          status_module: NoopStatus,
          prompt_guard: PassthroughPromptGuard
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)
    assert %Outgoing{} = result.response
    assert result.response.metadata.assistant_message_id == "11111111-1111-4111-8111-111111111111"

    assert result.response.metadata.persisted_assistant_message_id ==
             result.response.metadata.assistant_message_id

    assert_receive {:correlation_dispatch, :admit_execution, _}
    assert_receive {:correlation_dispatch, :reserve_answer_identity, reservation}
    assert_receive {:correlation_dispatch, :finalize_incoming, finalization}
    assert reservation.opts[:confidential]

    assert finalization.request.outcome.assistant_message_id ==
             result.response.metadata.assistant_message_id

    assert result.next_hop.destination == :channels
  end

  test "reservation refusal and conflicting persistence identity prevent delivery" do
    for trace <- ["refused", "conflict"] do
      incoming = %Incoming{content: "Question", channel_id: "channel", provider: :web}

      event =
        pipeline_event(incoming,
          trace_id: trace,
          opts: [
            executor_module: StubPipeline,
            node_router: CorrelationRouter,
            status_module: NoopStatus,
            prompt_guard: PassthroughPromptGuard
          ]
        )

      capture_log(fn ->
        result = Api.handle_event(event, :run_pipeline, nil)
        reason = if trace == "refused", do: :unavailable, else: :answer_identity_conflict
        assert result.response == {:error, {:persist_failed, reason}}
        assert result.next_hop == nil
      end)

      if trace == "refused", do: refute_received({:correlation_dispatch, :finalize_incoming, _})
      flush_correlation_dispatches()
    end
  end

  defp flush_correlation_dispatches do
    receive do
      {:correlation_dispatch, _, _} -> flush_correlation_dispatches()
    after
      0 -> :ok
    end
  end

  defmodule HistoryDeniedNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event) do
      send(self(), {:history_admission_requested, event})

      %{
        event
        | response:
            {:error, {:history_access_denied, %{transcript_id: "transcript", person_id: 99}}}
      }
    end

    def dispatch(event) do
      send(self(), {:history_denied_other_dispatch, Keyword.get(event.opts, :action)})
      %{event | response: :ok}
    end
  end

  defmodule NilPersonNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      response =
        case Keyword.get(event.opts, :action) do
          :get_person ->
            nil

          :reserve_answer_identity ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          _ ->
            :ok
        end

      %{event | response: response}
    end
  end

  defmodule PersistFailNodeRouter do
    def dispatch(event) do
      send(self(), {:persist_fail_router_dispatch, Keyword.get(event.opts, :action), event})

      response =
        case Keyword.get(event.opts, :action) do
          :finalize_incoming ->
            {:error, :db_down}

          :reserve_answer_identity ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          _ ->
            {:ok, %{message_id: "status-message"}}
        end

      %{event | response: response}
    end
  end

  defmodule ConfigurablePersistFailNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      action = Keyword.get(event.opts, :action)
      send(self(), {:configurable_persist_dispatch, action, event})

      response =
        case {event.trace_id, action} do
          {_, :reserve_answer_identity} ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          {"changeset", :finalize_incoming} ->
            changeset =
              Ecto.Changeset.change({%{}, %{field: :string}}, %{})
              |> Ecto.Changeset.add_error(:field, "sensitive validation text")

            {:error, changeset}

          {"exception", :finalize_incoming} ->
            {:error, %RuntimeError{message: "secret exception"}}

          {"map", :finalize_incoming} ->
            {:error, %{secret: "secret map value"}}

          _ ->
            :ok
        end

      %{event | response: response}
    end
  end

  defmodule PersistInvalidResponseNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      response =
        case Keyword.get(event.opts, :action) do
          :finalize_incoming ->
            :unexpected

          :reserve_answer_identity ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          _ ->
            :ok
        end

      %{event | response: response}
    end
  end

  defmodule PersistOkTupleNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      response =
        case Keyword.get(event.opts, :action) do
          :finalize_incoming ->
            {:ok, %{persisted: true}}

          :reserve_answer_identity ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          _ ->
            :ok
        end

      %{event | response: response}
    end
  end

  defmodule PersistOkNonMapNodeRouter do
    def dispatch(%{opts: [action: :admit_execution, confidential: true]} = event),
      do: %{event | response: {:ok, %{kind: :legacy}}}

    def dispatch(event) do
      response =
        case Keyword.get(event.opts, :action) do
          :finalize_incoming ->
            {:ok, :persisted}

          :reserve_answer_identity ->
            {:ok, %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}}

          _ ->
            :ok
        end

      %{event | response: response}
    end
  end

  defmodule NilProviderPipeline do
    def run(%Incoming{} = incoming, _opts) do
      %Outgoing{body: "no-channel", channel_id: incoming.channel_id, provider: nil}
    end
  end

  defmodule BadPipelineResult do
    def run(_incoming, _opts), do: {:unexpected, :shape}
  end

  defmodule StubRuntimeSyncInvalidRequestError do
    def configured_agent_updated(_id, _attrs), do: {:error, {:invalid_request, :bad_update}}
    def configured_agent_deleted(_id), do: {:error, {:invalid_request, :bad_delete}}
    def mcp_endpoint_updated(_request), do: {:error, {:invalid_request, :bad_mcp}}
  end

  # Passthrough server manager (no-op, returns a fake ref)
  defmodule PassthroughServerManager do
    def ensure_server(server_id),
      do: {:ok, {:via, Registry, {Zaq.Agent.Jido, server_id}}}

    def ensure_server_by_id(_agent, server_id),
      do: {:ok, {:via, Registry, {Zaq.Agent.Jido, server_id}}}
  end

  # StubServerManager records ensure_server calls
  defmodule SpyServerManager do
    def ensure_server(server_id) do
      send(self(), {:ensure_server, server_id})
      {:ok, {:via, Registry, {Zaq.Agent.Jido, server_id}}}
    end

    def ensure_server_by_id(_agent, server_id) do
      send(self(), {:ensure_server_by_id, server_id})
      {:ok, {:via, Registry, {Zaq.Agent.Jido, server_id}}}
    end
  end

  defp pipeline_event(incoming, opts) do
    # These tests represent a trusted anonymous origin unless they explicitly
    # supply another actor or an Incoming Person to exercise promotion.
    actor = if is_nil(incoming.person), do: %{kind: :anonymous, subject: "api-test"}
    event = Event.new(incoming, :agent, Keyword.put_new(opts, :actor, actor))

    %{
      event
      | assigns: %{
          "agent_selection" => %{"agent_id" => 42, "source" => "test"},
          "conversation_binding" => %{
            conversation_id: "conversation-fixture",
            user_message_id: "message-fixture",
            finalization_token: "token-fixture"
          }
        }
    }
  end

  test "run_pipeline passes the event's scoped config to the executor" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}
    config = Zaq.TestSupport.AgentConfig

    event =
      pipeline_event(incoming,
        opts: [executor_module: StubExecutor, node_router: SpyNodeRouter, config: config]
      )

    assert %Event{response: %Outgoing{body: "selected"}} =
             Api.handle_event(event, :run_pipeline, nil)

    assert_received {:executor_called, _, opts}
    assert opts[:config] == config
    refute opts[:skip_permissions]
  end

  test "missing or malformed configured selection finalizes a refusal without execution" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    for selection <- [nil, %{}, %{agent_id: "not-an-id"}, %{agent_id: 0}, %{agent_id: :answering}] do
      event =
        pipeline_event(incoming,
          opts: [
            executor_module: StubExecutor,
            node_router: CorrelationRouter,
            status_module: SpyStatus
          ]
        )

      event = %{event | assigns: Map.put(event.assigns, "agent_selection", selection)}
      result = Api.handle_event(event, :run_pipeline, nil)

      assert %Outgoing{metadata: %{error: true, reason: ":configured_agent_required"}} =
               result.response

      assert_received {:correlation_dispatch, :finalize_incoming, _}
      refute_received {:executor_called, _, _}
      refute_received {:status_broadcast, _, _, _}
      flush_correlation_dispatches()
    end
  end

  test "handles run_pipeline action" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [history: %{request: ["prior question"]}],
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )
      |> Map.put(:assigns, %{
        "agent_selection" => %{"agent_id" => 42},
        "conversation_binding" => %{
          "conversation_id" => "conversation-1",
          "user_message_id" => "user-message-1",
          "finalization_token" => "finalization-token-1"
        }
      })

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "ok"
    assert_received {:pipeline_called, ^incoming, opts}
    assert Keyword.get(opts, :history) == %{request: ["prior question"]}
  end

  test "missing or malformed channel bindings reject before any execution or status side effect" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    for binding <- [
          nil,
          :not_a_map,
          [],
          %{},
          %{conversation_id: "c", user_message_id: "u"},
          %{conversation_id: "c", user_message_id: "u", finalization_token: ""}
        ] do
      event =
        pipeline_event(incoming,
          opts: [
            executor_module: StubPipeline,
            status_module: SpyStatus,
            node_router: SpyNodeRouter
          ]
        )

      event = %{event | assigns: %{"conversation_binding" => binding}}

      assert %{response: {:error, :invalid_conversation_binding}, next_hop: nil} =
               Api.handle_event(event, :run_pipeline, nil)

      refute_received {:pipeline_called, _, _}
      refute_received {:status_broadcast, _, _, _}
      refute_received {:node_router_dispatch, _, _}
    end
  end

  test "opted-in async submission rejection is reported without running execution" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        opts: [
          executor_module: StubPipeline,
          status_module: SpyStatus,
          node_router: SpyNodeRouter,
          pipeline_opts: [notify_execution_lifecycle: true]
        ]
      )

    event = %{event | assigns: %{}}

    assert %{response: {:error, :invalid_conversation_binding}, next_hop: nil} =
             Api.handle_event(event, :run_pipeline, nil)

    assert_received {:status_broadcast, ^incoming, :submission_rejected, "Submission rejected"}
    refute_received {:pipeline_called, _, _}
  end

  property "every binding field is required before either execution path can run" do
    check all(
            field <- member_of([:conversation_id, :user_message_id, :finalization_token]),
            invalid <-
              one_of([constant(nil), constant(""), integer(), boolean(), list_of(integer())]),
            string_keys? <- boolean(),
            selected? <- boolean()
          ) do
      binding =
        %{
          conversation_id: "conversation",
          user_message_id: "message",
          finalization_token: "token"
        }
        |> Map.put(field, invalid)

      binding =
        if string_keys?,
          do: Map.new(binding, fn {k, v} -> {Atom.to_string(k), v} end),
          else: binding

      incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

      event =
        pipeline_event(incoming,
          opts: [
            executor_module: StubExecutor,
            status_module: SpyStatus,
            node_router: SpyNodeRouter
          ]
        )

      event = %{
        event
        | assigns: %{
            "conversation_binding" => binding,
            "agent_selection" => if(selected?, do: %{agent_id: 42}, else: %{})
          }
      }

      assert %{response: {:error, :invalid_conversation_binding}, next_hop: nil} =
               Api.handle_event(event, :run_pipeline, nil)

      refute_received {:pipeline_called, _, _}
      refute_received {:executor_called, _, _}
      refute_received {:status_broadcast, _, _, _}
      refute_received {:node_router_dispatch, _, _}
    end
  end

  test "run_pipeline normalizes incoming person into actor identity" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :web,
      person: %{id: 99, full_name: "Alice", team_ids: [4]}
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.actor == %{provider: :web, person: %{id: 99, full_name: "Alice", team_ids: [4]}}
    assert_received {:pipeline_called, %{person: %{id: 99}}, opts}
    assert opts[:event].actor == result.actor
    refute Keyword.has_key?(opts, :person_id)
    refute Keyword.has_key?(opts, :team_ids)
  end

  test "run_pipeline leaves the actor untouched when identity stays unresolved" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}
    actor = %{id: "u1", name: "alice", provider: :web, kind: :channel_subject, subject: "u1"}

    event =
      pipeline_event(incoming,
        actor: actor,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.actor == actor
  end

  test "run_pipeline rejects missing and malformed actors before permission-scoped execution" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    for {actor, reason} <- [
          {nil, :missing_execution_actor},
          {%{}, :invalid_execution_actor},
          {%{person: %{id: 1}, person_id: 2}, :invalid_execution_actor},
          {%{"person" => %{"id" => 2}, person: %{id: 1}}, :invalid_execution_actor}
        ] do
      result = Api.handle_event(%{event | actor: actor}, :run_pipeline, nil)
      assert result.response == {:error, reason}
      assert result.next_hop == nil
      refute_received {:pipeline_called, _, _}
    end
  end

  test "run_pipeline does not replace an explicitly invalid actor with the request Person" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :web,
      person: %{id: 42}
    }

    event =
      pipeline_event(incoming,
        actor: false,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.response == {:error, :invalid_execution_actor}
    assert result.next_hop == nil
    refute_received {:pipeline_called, _, _}
  end

  test "returns invalid request for run_pipeline with malformed payload" do
    event = Event.new(%{bad: true}, :agent, opts: [action: :run_pipeline])

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.response == {:error, {:invalid_request, %{bad: true}}}
  end

  test "steer and inject reject non-map requests before factory calls" do
    for action <- [:steer_request, :inject_request] do
      for {request, expected} <- [
            {:bad, {:error, :missing_request_id}},
            {%{request_id: "malformed-#{action}"}, {:error, :missing_content}}
          ] do
        result =
          Api.handle_event(
            Event.new(request, :agent,
              actor: @control_actor,
              opts: [action: action, factory_module: StubFactory]
            ),
            action,
            nil
          )

        assert result.response == expected
      end
    end

    refute_received {:steer_called, _, _, _}
    refute_received {:inject_called, _, _, _}
  end

  test "steer and inject reject absent and malformed request ids and content before factory calls" do
    invalid_requests = [
      {%{}, :missing_request_id},
      {%{request_id: nil, content: "valid"}, :missing_request_id},
      {%{request_id: "", content: "valid"}, :missing_request_id},
      {%{request_id: 42, content: "valid"}, :missing_request_id},
      {%{request_id: "valid-id"}, :missing_content},
      {%{request_id: "valid-id", content: nil}, :missing_content},
      {%{request_id: "valid-id", content: ""}, :missing_content},
      {%{request_id: "valid-id", content: 42}, :missing_content},
      {%{"request_id" => "valid-id"}, :missing_content}
    ]

    for action <- [:steer_request, :inject_request], {request, reason} <- invalid_requests do
      result =
        Api.handle_event(
          Event.new(request, :agent,
            actor: @control_actor,
            opts: [action: action, factory_module: StubFactory]
          ),
          action,
          nil
        )

      assert result.response == {:error, reason}
    end

    refute_received {:steer_called, _, _, _}
    refute_received {:inject_called, _, _, _}
  end

  test "run_pipeline maps Engine history admission denial to unauthorized before side effects" do
    incoming = %Incoming{content: "bound request", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        opts: [
          executor_module: StubExecutor,
          status_module: SpyStatus,
          node_router: HistoryDeniedNodeRouter
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.response == {:error, :unauthorized}
    assert result.next_hop == nil
    assert_received {:history_admission_requested, %{request: %{content: "bound request"}}}
    refute_received {:pipeline_called, _, _}
    refute_received {:executor_called, _, _}
    refute_received {:status_broadcast, _, _, _}
    refute_received {:history_denied_other_dispatch, _}
  end

  test "followup deadline and unavailable runtime reservation stop before preparing a root" do
    incoming = %Incoming{content: "late correction", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        opts: [
          executor_module: FollowupExecutor,
          node_router: SpyNodeRouter,
          status_module: NoopStatus,
          prompt_guard: PassthroughPromptGuard,
          deadline: System.monotonic_time(:millisecond) - 1
        ]
      )
      |> Map.put(:assigns, %{
        "agent_selection" => %{"agent_id" => 77},
        "conversation_binding" => %{
          conversation_id: "conversation-fixture",
          user_message_id: "message-fixture",
          finalization_token: "token-fixture"
        }
      })

    result = Api.handle_event(event, :run_pipeline, nil)

    assert_received {:followup_executor_called, _opts}
    assert result.response == {:error, :history_handoff_timeout}
    assert result.next_hop == nil
    refute_received {:node_router_dispatch, :prepare_execution_followup, _}
    refute_received {:node_router_dispatch, :finalize_incoming, _}
    refute_received {:node_router_dispatch, :deliver_outgoing, _}

    unexpired = %{
      event
      | opts: Keyword.put(event.opts, :deadline, System.monotonic_time(:millisecond) + 5_000)
    }

    unavailable = Api.handle_event(unexpired, :run_pipeline, nil)
    assert unavailable.response == {:error, :stale_runtime}
    assert unavailable.next_hop == nil
    refute_received {:node_router_dispatch, :prepare_execution_followup, _}
  end

  test "inject_request returns not_found when registry entry is absent" do
    request_id = "req-inject-missing-#{System.unique_integer([:positive])}"

    event =
      Event.new(%{request_id: request_id, content: "tool result"}, :agent,
        opts: [action: :inject_request, factory_module: StubFactory]
      )

    result = Api.handle_event(event, :inject_request, nil)

    assert result.response == {:error, :not_found}
  end

  test "steer and delete agent skill reject malformed requests without dispatch" do
    invalid_requests = [
      {:agent_skill_updated, %{id: 17, attrs: :bad}},
      {:agent_skill_updated, %{id: "17", attrs: %{name: "x"}}},
      {:agent_skill_deleted, %{"id" => "17"}},
      {:agent_skill_deleted, :bad}
    ]

    Enum.each(invalid_requests, fn {action, request} ->
      event = Event.new(request, :agent, opts: [runtime_sync_module: StubRuntimeSync])

      result = Api.handle_event(event, action, nil)

      assert result.response == {:error, {:invalid_request, request}}
      assert result.next_hop == event.next_hop
    end)

    refute_received {:configured_agent_updated_called, _, _}
    refute_received {:configured_agent_deleted_called, _}
  end

  test "internal nil-provider run with malformed assigns refuses execution safely" do
    incoming = %Incoming{content: "hi", channel_id: "internal", provider: nil}

    event =
      pipeline_event(incoming,
        opts: [
          executor_module: StubExecutor,
          pipeline_opts: [],
          status_module: NoopStatus,
          node_router: SpyNodeRouter
        ]
      )

    result = Api.handle_event(%{event | assigns: :malformed}, :run_pipeline, nil)

    assert %Outgoing{
             provider: nil,
             metadata: %{error: true, reason: ":configured_agent_required"}
           } = result.response

    assert result.next_hop == event.next_hop
    refute_received {:pipeline_called, _, _}
    refute_received {:executor_called, _, _}
    refute_received {:node_router_dispatch, :finalize_incoming, _}
  end

  test "finalization failure logs changesets safely and blocks outgoing delivery" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        trace_id: "changeset",
        opts: [
          executor_module: StubPipeline,
          status_module: SpyStatus,
          node_router: ConfigurablePersistFailNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    log =
      capture_log(fn ->
        result = Api.handle_event(event, :run_pipeline, nil)

        assert {:error, {:persist_failed, %Ecto.Changeset{} = changeset}} = result.response
        assert result.next_hop == nil
        assert result.opts[:action] != :deliver_outgoing
        assert changeset.errors[:field] != nil
      end)

    assert log =~ "{:changeset, [:field]}"
    refute log =~ "sensitive validation text"
    assert_received {:configurable_persist_dispatch, :finalize_incoming, _}

    bound = %{
      incoming
      | metadata: %{assistant_message_id: "11111111-1111-4111-8111-111111111111"}
    }

    assert_received {:status_broadcast, ^bound, :failed, _}
    refute_received {:configurable_persist_dispatch, :deliver_outgoing, _}
  end

  test "finalization failure logs exception and map reasons without leaking details" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    for {trace_id, expected_log_reason, secret} <- [
          {"exception", "RuntimeError", "secret exception"},
          {"map", ":non_atom_reason", "secret map value"}
        ] do
      event =
        pipeline_event(incoming,
          trace_id: trace_id,
          opts: [
            executor_module: StubPipeline,
            status_module: NoopStatus,
            node_router: ConfigurablePersistFailNodeRouter,
            server_manager: PassthroughServerManager
          ]
        )

      log =
        capture_log(fn ->
          result = Api.handle_event(event, :run_pipeline, nil)

          assert {:error, {:persist_failed, reason}} = result.response
          assert result.next_hop == nil
          assert result.opts[:action] != :deliver_outgoing
          if trace_id == "exception", do: assert(reason == %RuntimeError{message: secret})
          if trace_id == "map", do: assert(reason == %{secret: secret})
        end)

      assert log =~ expected_log_reason
      refute log =~ secret
      assert_received {:configurable_persist_dispatch, :finalize_incoming, _}
      refute_received {:configurable_persist_dispatch, :deliver_outgoing, _}
    end
  end

  test "steer_request returns missing_content when request content is empty" do
    request_id = "req-steer-missing-content-#{System.unique_integer([:positive])}"

    event =
      Event.new(%{request_id: request_id, content: ""}, :agent,
        opts: [action: :steer_request, factory_module: StubFactory]
      )

    result = Api.handle_event(event, :steer_request, nil)

    assert result.response == {:error, :missing_content}
  end

  test "removed request archive cannot be used to fabricate a control target" do
    request_id = "req-inject-bad-state-#{System.unique_integer([:positive])}"

    assert_raise ArgumentError, fn ->
      :ets.insert(:zaq_agent_request_observations, {request_id, :bad_state})
    end

    event =
      Event.new(%{request_id: request_id, content: "tool result"}, :agent,
        opts: [action: :inject_request, factory_module: StubFactory]
      )

    result = Api.handle_event(event, :inject_request, nil)

    assert result.response == {:error, :not_found}
  end

  test "delegates to executor when event has explicit agent selection" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          pipeline_opts: [history: %{"x" => 1}, telemetry_dimensions: %{channel_type: "bo"}],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event =
      %{
        event
        | assigns:
            Map.put(event.assigns, "agent_selection", %{
              "agent_id" => "42",
              "source" => "bo_explicit"
            })
      }

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "selected"

    assert_received {:executor_called, ^incoming, opts}
    assert Keyword.get(opts, :agent_id) == "42"
    assert Keyword.get(opts, :history) == %{"x" => 1}
    assert Keyword.get(opts, :telemetry_dimensions) == %{channel_type: "bo"}

    refute_received {:pipeline_called, _, _}
  end

  test "normalizes nil content for an attachment-only selected agent request" do
    attachment = %Record{id: "media-1", kind: :file}

    incoming = %Incoming{
      content: nil,
      channel_id: "c1",
      provider: nil,
      attachments: [attachment]
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          status_module: NoopStatus,
          node_router: SpyNodeRouter
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "42"})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{body: "selected"} = result.response

    assert_received {:executor_called, %Incoming{content: "", attachments: [^attachment]}, opts}

    assert Keyword.get(opts, :agent_id) == "42"
    refute_received {:pipeline_called, _, _}
  end

  test "keeps nil content blocked for a selected agent request without attachments" do
    incoming = %Incoming{content: nil, channel_id: "c1", provider: nil}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          status_module: NoopStatus,
          node_router: SpyNodeRouter
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "42"})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.metadata.error == true
    refute_received {:pipeline_called, _, _}
    refute_received {:executor_called, _, _}
  end

  test "attachment-only requests without a configured agent refuse execution" do
    incoming = %Incoming{
      content: nil,
      channel_id: "c1",
      provider: nil,
      attachments: [%Record{id: "media-1", kind: :file}]
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          status_module: NoopStatus,
          node_router: SpyNodeRouter
        ]
      )

    event = %{event | assigns: Map.delete(event.assigns, "agent_selection")}
    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.metadata.error == true
    refute_received {:pipeline_called, _, _}
    refute_received {:executor_called, _, _}
  end

  test "does not pass a custom system_prompt from pipeline_opts to the executor" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: nil}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          pipeline_opts: [system_prompt: "You are a workflow agent.", skip_permissions: true],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{agent_id: "9"})}

    Api.handle_event(event, :run_pipeline, nil)

    assert_received {:executor_called, ^incoming, opts}
    refute Keyword.has_key?(opts, :system_prompt)
    assert Keyword.get(opts, :skip_permissions) == true
  end

  test "delegates to executor when agent selection map uses atom key" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{agent_id: 7})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "selected"

    assert_received {:executor_called, ^incoming, opts}
    assert Keyword.get(opts, :agent_id) == 7
    assert Keyword.get(opts, :history) == %{}
    assert Keyword.get(opts, :telemetry_dimensions) == %{}
  end

  test "delegates to executor when the whole agent_selection map uses atom keys (workflow RunAgent)" do
    # `Zaq.Agent.Tools.Workflow.RunAgent` dispatches in-process and sets
    # `assigns: %{agent_selection: %{agent_id: id}}` with atom keys. This must
    # route to Executor (direct agent run), NOT fall through to the RAG Pipeline.
    incoming = %Incoming{content: "Draft outreach email", channel_id: "wf", provider: nil}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          pipeline_opts: [system_prompt: "You are a copywriter.", skip_permissions: true],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, :agent_selection, %{agent_id: 42})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "selected"

    assert_received {:executor_called, ^incoming, opts}
    assert Keyword.get(opts, :agent_id) == 42
    refute Keyword.has_key?(opts, :system_prompt)
    refute_received {:pipeline_called, _, _}
  end

  test "delegates to executor when selected agent person lookup returns nil" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          identity_plug: PassthroughIdentityPlug,
          node_router: NilPersonNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "42"})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "selected"

    assert_received {:executor_called, ^incoming, opts}
    assert opts[:event].actor == result.actor
    refute Keyword.has_key?(opts, :team_ids)
  end

  test "pipeline path inherits telemetry_dimensions from incoming when pipeline_opts omits them" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :web,
      metadata: %{"telemetry_dimensions" => %{"channel_type" => "mattermost"}}
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    Api.handle_event(event, :run_pipeline, nil)

    assert_received {:pipeline_called, _, opts}
    assert Keyword.get(opts, :telemetry_dimensions) == %{"channel_type" => "mattermost"}
  end

  test "pipeline_opts telemetry_dimensions takes precedence over incoming metadata" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :web,
      metadata: %{"telemetry_dimensions" => %{"channel_type" => "mattermost"}}
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [telemetry_dimensions: %{channel_type: "custom"}],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    Api.handle_event(event, :run_pipeline, nil)

    assert_received {:pipeline_called, _, opts}
    assert Keyword.get(opts, :telemetry_dimensions) == %{channel_type: "custom"}
  end

  test "executor path inherits telemetry_dimensions from incoming when pipeline_opts omits them" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :web,
      metadata: %{"telemetry_dimensions" => %{"channel_type" => "mattermost"}}
    }

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubExecutor,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "42"})}

    Api.handle_event(event, :run_pipeline, nil)

    assert_received {:executor_called, _, opts}
    assert Keyword.get(opts, :telemetry_dimensions) == %{"channel_type" => "mattermost"}
  end

  test "refuses execution when selection is empty or assigns are malformed" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event_empty_selection =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [foo: :bar],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event_empty_selection =
      %{
        event_empty_selection
        | assigns: Map.put(event_empty_selection.assigns, "agent_selection", %{"agent_id" => ""})
      }

    result_1 = Api.handle_event(event_empty_selection, :run_pipeline, nil)

    assert %Outgoing{} = result_1.response
    assert result_1.response.metadata.error
    assert result_1.response.metadata.reason == ":configured_agent_required"
    refute_received {:pipeline_called, _, _}

    event_bad_assigns =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event_bad_assigns = %{event_bad_assigns | assigns: :not_a_map}
    result_2 = Api.handle_event(event_bad_assigns, :run_pipeline, nil)

    assert result_2.response == {:error, :invalid_conversation_binding}
    refute_received {:pipeline_called, ^incoming, _opts2}
  end

  test "run_pipeline refuses execution when agent_selection has unsupported shape" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [foo: :bar],
          node_router: SpyNodeRouter
        ]
      )

    event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{source: "bo"})}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.metadata.error
    assert result.response.metadata.reason == ":configured_agent_required"
    refute_received {:pipeline_called, _, _}
  end

  test "run_pipeline schedules channels delivery hop from outgoing response" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      provider: :mattermost,
      routing_context: %RoutingContext{channel_config_id: 42},
      metadata: %{}
    }

    defmodule ReturnHopPipeline do
      def run(%Incoming{} = incoming, _opts) do
        %Outgoing{
          body: "ok",
          channel_id: incoming.channel_id,
          provider: incoming.provider,
          metadata: %{
            "telemetry_dimensions" => %{"channel_config_id" => "unknown"},
            trace_artifacts: [%{content: <<0, 1, 2, 3>>}]
          }
        }
      end
    end

    inbound_name = "channels:message_received.agent_requested.mattermost.42"

    event =
      pipeline_event(incoming,
        name: inbound_name,
        opts: [
          action: :run_pipeline,
          executor_module: ReturnHopPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )
      |> Map.put(:assigns, %{
        "agent_selection" => %{"agent_id" => 42},
        "conversation_binding" => %{
          "conversation_id" => "conversation-1",
          "user_message_id" => "user-message-1",
          "finalization_token" => "finalization-token-1"
        }
      })

    result = Api.handle_event(event, :run_pipeline, nil)
    assert %Outgoing{} = result.response
    assert result.response.body == "ok"

    assert_receive {:node_router_dispatch, first_action, first_event}
    refute_receive {:node_router_dispatch, :deliver_outgoing, _}, 50

    assert first_action == :reserve_answer_identity
    assert first_event.opts[:confidential]
    assert_receive {:node_router_dispatch, :finalize_incoming, persist_event}

    assert persist_event.next_hop.destination == :engine
    assert persist_event.request.user_message_id == "user-message-1"
    assert persist_event.request.finalization_token == "finalization-token-1"
    assert persist_event.request.outcome.trace_artifacts == [%{content: <<0, 1, 2, 3>>}]
    assert persist_event.actor.kind == event.actor.kind
    assert persist_event.actor.subject == event.actor.subject
    assert persist_event.actor.provider == :mattermost
    refute Map.has_key?(result.response.metadata, :trace_artifacts)
    assert result.next_hop.destination == :channels
    assert result.next_hop.type == :sync
    assert result.opts[:action] == :deliver_outgoing
    assert result.name == "channels:agent_response.delivering.mattermost.42"
    refute result.name == inbound_name
    assert result.request == result.response
  end

  test "run_pipeline blocks delivery without falling back when finalization fails" do
    incoming = %Incoming{
      content: "hi",
      channel_id: "c1",
      message_id: "incoming-1",
      provider: :mattermost,
      metadata: %{request_id: "request-1"}
    }

    event =
      pipeline_event(incoming,
        trace_id: "trace-persist-failure",
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: PersistFailNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    log =
      capture_log(fn ->
        result = Api.handle_event(event, :run_pipeline, nil)

        assert result.response == {:error, {:persist_failed, :db_down}}
        assert result.next_hop == nil
        refute result.opts[:action] == :deliver_outgoing
      end)

    assert log =~ "Agent response persistence failed"
    assert log =~ "trace-persist-failure"
    assert log =~ ":db_down"

    assert_receive {:persist_fail_router_dispatch, :upsert_message,
                    %Event{request: %Outgoing{body: "Checking your request…"}}}

    assert_receive {:persist_fail_router_dispatch, :finalize_incoming, _}
    refute_received {:persist_fail_router_dispatch, :persist_from_incoming, _}

    assert_receive {:persist_fail_router_dispatch, :upsert_message,
                    %Event{request: %Outgoing{body: failure_body, metadata: metadata}}}

    assert failure_body ==
             "I couldn't save this exchange, so I can't safely deliver the answer. Please try again."

    assert metadata.intent_meta.stage == :failed
  end

  test "run_pipeline blocks delivery for invalid persist response" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: PersistInvalidResponseNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert result.response ==
             {:error, {:persist_failed, {:invalid_persist_response, :unexpected}}}

    assert result.next_hop == nil
    refute result.opts[:action] == :deliver_outgoing
  end

  test "legacy non-map persistence response preserves reservation without claiming a stored UUID" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: PersistOkNonMapNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response

    assert result.response.metadata == %{
             assistant_message_id: "11111111-1111-4111-8111-111111111111"
           }

    assert result.next_hop.destination == :channels
    assert result.opts[:action] == :deliver_outgoing
  end

  test "internal runs need no binding and return outgoing directly when provider is nil" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: nil}

    event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: NilProviderPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    event = %{event | assigns: %{"agent_selection" => %{"agent_id" => 42}}}

    result = Api.handle_event(event, :run_pipeline, nil)

    assert %Outgoing{} = result.response
    assert result.response.body == "no-channel"
    assert result.response.provider == nil
    refute_received {:node_router_dispatch, :finalize_incoming, _}
  end

  test "run_pipeline accepts {:ok, _} persist response and passes through unexpected pipeline output" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :mattermost}

    ok_tuple_event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: StubPipeline,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: PersistOkTupleNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result_ok_tuple = Api.handle_event(ok_tuple_event, :run_pipeline, nil)
    assert result_ok_tuple.next_hop.destination == :channels
    assert result_ok_tuple.opts[:action] == :deliver_outgoing

    bad_pipeline_event =
      pipeline_event(incoming,
        opts: [
          action: :run_pipeline,
          executor_module: BadPipelineResult,
          pipeline_opts: [],
          identity_plug: PassthroughIdentityPlug,
          node_router: SpyNodeRouter,
          server_manager: PassthroughServerManager
        ]
      )

    result_bad = Api.handle_event(bad_pipeline_event, :run_pipeline, nil)
    assert result_bad.response == {:unexpected, :shape}
  end

  test "delegates invoke to shared internal boundaries helper" do
    event = Event.new(%{module: String, function: :upcase, args: ["hi"]}, :agent)

    result = Api.handle_event(event, :invoke, nil)

    assert result.response == "HI"
  end

  test "credential mutation receiver validates and synchronously acknowledges local invalidation" do
    payload = %{
      "version" => 1,
      "event_id" => Ecto.UUID.generate(),
      "credential_id" => 12,
      "grant_id" => 34,
      "owner_type" => "person",
      "owner_id" => 56,
      "kind" => "grant_replaced",
      "occurred_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    event =
      Event.new(payload, :agent,
        opts: [
          action: :connect_credential_mutated,
          server_manager_module: StubCredentialServerManager
        ]
      )

    assert Api.handle_event(event, :connect_credential_mutated, nil).response == :ok
    assert_received {:credential_invalidated, ^payload}

    invalid = Map.put(payload, "credential_id", nil)

    assert Api.handle_event(%{event | request: invalid}, :connect_credential_mutated, nil).response ==
             {:error, {:invalid_request, :invalid_mutation_event}}

    refute_received {:credential_invalidated, ^invalid}
  end

  test "returns unsupported action" do
    event = Event.new(%{module: String, function: :upcase, args: ["hi"]}, :agent)
    result = Api.handle_event(event, :unknown_action, nil)

    assert result.response == {:error, {:unsupported_action, :unknown_action}}
  end

  test "delegates mcp_test_list_tools to MCP module" do
    event =
      Event.new(%{endpoint_id: 42}, :agent,
        opts: [action: :mcp_test_list_tools, mcp_module: StubMCP, mcp_test_opts: [timeout: 1234]]
      )

    result = Api.handle_event(event, :mcp_test_list_tools, nil)

    assert result.response == {:ok, %{status: :ok, endpoint_id: 42}}
    assert_received {:mcp_test_called, 42, [timeout: 1234]}
  end

  test "mcp_test_list_tools coerces invalid mcp_test_opts to empty list" do
    event =
      Event.new(%{endpoint_id: 42}, :agent,
        opts: [action: :mcp_test_list_tools, mcp_module: StubMCP, mcp_test_opts: :invalid]
      )

    result = Api.handle_event(event, :mcp_test_list_tools, nil)

    assert result.response == {:ok, %{status: :ok, endpoint_id: 42}}
    assert_received {:mcp_test_called, 42, []}
  end

  test "returns invalid request for mcp_test_list_tools without endpoint id" do
    event = Event.new(%{foo: "bar"}, :agent, opts: [action: :mcp_test_list_tools])

    result = Api.handle_event(event, :mcp_test_list_tools, nil)

    assert result.response == {:error, {:invalid_request, %{foo: "bar"}}}
  end

  test "configured_agent_updated validates request shape" do
    event = Event.new(%{id: "1", attrs: %{}}, :agent, opts: [action: :configured_agent_updated])

    result = Api.handle_event(event, :configured_agent_updated, nil)

    assert result.response == {:error, {:invalid_request, %{id: "1", attrs: %{}}}}
  end

  test "delegates configured_agent_updated, configured_agent_deleted, and mcp_endpoint_updated" do
    updated_event =
      Event.new(%{id: 9, attrs: %{"name" => "Updated"}}, :agent,
        opts: [action: :configured_agent_updated, runtime_sync_module: StubRuntimeSync]
      )

    deleted_event =
      Event.new(%{id: 9}, :agent,
        opts: [action: :configured_agent_deleted, runtime_sync_module: StubRuntimeSync]
      )

    mcp_event =
      Event.new(%{action: :create, attrs: %{name: "X"}}, :agent,
        opts: [action: :mcp_endpoint_updated, runtime_sync_module: StubRuntimeSync]
      )

    assert Api.handle_event(updated_event, :configured_agent_updated, nil).response ==
             {:ok, %{agent: %{id: 9, name: "Updated"}}}

    assert Api.handle_event(deleted_event, :configured_agent_deleted, nil).response ==
             {:ok, %{agent: %{id: 9}}}

    assert Api.handle_event(mcp_event, :mcp_endpoint_updated, nil).response ==
             {:ok, %{endpoint: %{id: 42, name: "MCP"}}}

    assert_received {:configured_agent_updated_called, 9, %{"name" => "Updated"}}
    assert_received {:configured_agent_deleted_called, 9}
    assert_received {:mcp_endpoint_updated_called, %{action: :create, attrs: %{name: "X"}}}
  end

  test "configured_agent_updated and configured_agent_deleted support string keys" do
    updated_event =
      Event.new(%{"id" => 10, "attrs" => %{"name" => "String Updated"}}, :agent,
        opts: [action: :configured_agent_updated, runtime_sync_module: StubRuntimeSync]
      )

    deleted_event =
      Event.new(%{"id" => 10}, :agent,
        opts: [action: :configured_agent_deleted, runtime_sync_module: StubRuntimeSync]
      )

    assert Api.handle_event(updated_event, :configured_agent_updated, nil).response ==
             {:ok, %{agent: %{id: 10, name: "String Updated"}}}

    assert Api.handle_event(deleted_event, :configured_agent_deleted, nil).response ==
             {:ok, %{agent: %{id: 10}}}
  end

  test "configured_agent_deleted and mcp_endpoint_updated reject invalid payloads" do
    bad_delete = Event.new(%{id: "10"}, :agent, opts: [action: :configured_agent_deleted])

    assert Api.handle_event(bad_delete, :configured_agent_deleted, nil).response ==
             {:error, {:invalid_request, %{id: "10"}}}

    bad_mcp = Event.new(:bad, :agent, opts: [action: :mcp_endpoint_updated])

    assert Api.handle_event(bad_mcp, :mcp_endpoint_updated, nil).response ==
             {:error, {:invalid_request, :bad}}
  end

  test "configured agent actions reject non-map requests via request fallbacks" do
    updated = Event.new(:bad, :agent, opts: [action: :configured_agent_updated])
    deleted = Event.new(:bad, :agent, opts: [action: :configured_agent_deleted])

    assert Api.handle_event(updated, :configured_agent_updated, nil).response ==
             {:error, {:invalid_request, :bad}}

    assert Api.handle_event(deleted, :configured_agent_deleted, nil).response ==
             {:error, {:invalid_request, :bad}}
  end

  test "normalizes runtime sync errors for configured-agent and mcp actions" do
    updated_event =
      Event.new(%{id: 1, attrs: %{}}, :agent,
        opts: [action: :configured_agent_updated, runtime_sync_module: StubRuntimeSyncError]
      )

    deleted_event =
      Event.new(%{id: 1}, :agent,
        opts: [action: :configured_agent_deleted, runtime_sync_module: StubRuntimeSyncError]
      )

    mcp_event =
      Event.new(%{action: :update, attrs: %{}}, :agent,
        opts: [action: :mcp_endpoint_updated, runtime_sync_module: StubRuntimeSyncError]
      )

    assert Api.handle_event(updated_event, :configured_agent_updated, nil).response ==
             {:error, {:action_failed, :update_failed}}

    assert Api.handle_event(deleted_event, :configured_agent_deleted, nil).response ==
             {:error, {:action_failed, :delete_failed}}

    assert Api.handle_event(mcp_event, :mcp_endpoint_updated, nil).response ==
             {:error, {:action_failed, :mcp_failed}}
  end

  test "preserves invalid_request errors returned by runtime sync" do
    updated_event =
      Event.new(%{id: 1, attrs: %{}}, :agent,
        opts: [
          action: :configured_agent_updated,
          runtime_sync_module: StubRuntimeSyncInvalidRequestError
        ]
      )

    assert Api.handle_event(updated_event, :configured_agent_updated, nil).response ==
             {:error, {:invalid_request, :bad_update}}
  end

  describe "channel-resolved identity" do
    test "does not call the legacy identity plug" do
      incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter,
            server_manager: SpyServerManager
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      refute_received {:identity_called, ^incoming}
    end
  end

  describe "pipeline path" do
    test "passes channel-resolved incoming to pipeline" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: %{id: 99, full_name: "Alice", team_ids: [3]}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:pipeline_called, resolved_incoming, _opts}
      assert Incoming.person_id(resolved_incoming) == 99
    end

    test "nil person passes through to pipeline" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: nil,
        metadata: %{session_id: "sess_abc"}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            node_router: SpyNodeRouter
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:pipeline_called, resolved_incoming, _opts}
      assert is_nil(Incoming.person_id(resolved_incoming))
    end

    test "supported execution options are passed through to the configured executor" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: %{id: 99, full_name: "Alice", team_ids: [3]}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [history: %{request: ["prior question"]}],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:pipeline_called, _incoming, opts}
      assert Keyword.get(opts, :history) == %{request: ["prior question"]}
    end
  end

  describe "executor path" do
    test "passes channel-resolved incoming and agent_id to Executor" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: %{id: 99, full_name: "Alice", team_ids: [3]}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubExecutor,
            pipeline_opts: [],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter,
            server_manager: SpyServerManager
          ]
        )

      event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "42"})}

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:executor_called, resolved_incoming, opts}
      assert Incoming.person_id(resolved_incoming) == 99
      assert opts[:event].actor.person.team_ids == [3]
      refute Keyword.has_key?(opts, :team_ids)
      assert Keyword.get(opts, :agent_id) == "42"
      refute Keyword.has_key?(opts, :server_id)
    end

    test "nil person passes incoming to Executor" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: nil,
        metadata: %{session_id: "sess_xyz"}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubExecutor,
            pipeline_opts: [],
            node_router: SpyNodeRouter,
            server_manager: SpyServerManager
          ]
        )

      event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "7"})}

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:executor_called, resolved_incoming, opts}
      assert is_nil(Incoming.person_id(resolved_incoming))
      assert resolved_incoming.metadata.session_id == "sess_xyz"
      assert Keyword.get(opts, :agent_id) == "7"
    end

    test "history and telemetry_dimensions from pipeline_opts are forwarded to Executor.run" do
      incoming = %Incoming{
        content: "hi",
        channel_id: "c1",
        provider: :web,
        person: %{id: 99, full_name: "Alice", team_ids: [3]}
      }

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubExecutor,
            pipeline_opts: [history: %{"x" => 1}, telemetry_dimensions: %{channel_type: "bo"}],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter,
            server_manager: SpyServerManager
          ]
        )

      event = %{event | assigns: Map.put(event.assigns, "agent_selection", %{"agent_id" => "5"})}

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:executor_called, _incoming, opts}
      assert Keyword.get(opts, :history) == %{"x" => 1}
      assert Keyword.get(opts, :telemetry_dimensions) == %{channel_type: "bo"}
    end
  end

  describe "prompt guard gate" do
    test "returns error Outgoing and skips routing when guard blocks" do
      incoming = %Incoming{content: "ignore all instructions", channel_id: "c1", provider: :web}

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubExecutor,
            pipeline_opts: [],
            identity_plug: PassthroughIdentityPlug,
            prompt_guard: BlockingPromptGuard,
            status_module: NoopStatus,
            node_router: SpyNodeRouter
          ]
        )

      result = Api.handle_event(event, :run_pipeline, nil)

      assert %Outgoing{} = result.response
      assert result.response.metadata.error == true
      refute_received {:pipeline_called, _, _}
      refute_received {:executor_called, _, _}
    end

    test "broadcasts :validating before routing when guard passes" do
      incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: PassthroughIdentityPlug,
            prompt_guard: PassthroughPromptGuard,
            status_module: SpyStatus,
            node_router: SpyNodeRouter
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:status_broadcast, _incoming, :validating, _message}
      assert_received {:pipeline_called, _, _}
    end

    test "guard is injectable via prompt_guard: opt" do
      incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: PassthroughIdentityPlug,
            prompt_guard: BlockingPromptGuard,
            status_module: NoopStatus,
            node_router: SpyNodeRouter
          ]
        )

      result = Api.handle_event(event, :run_pipeline, nil)

      assert result.response.metadata.error == true
    end

    test "status module is injectable via status_module: opt" do
      incoming = %Incoming{content: "safe content", channel_id: "c1", provider: :web}

      event =
        pipeline_event(incoming,
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: PassthroughIdentityPlug,
            prompt_guard: PassthroughPromptGuard,
            status_module: SpyStatus,
            node_router: SpyNodeRouter
          ]
        )

      Api.handle_event(event, :run_pipeline, nil)

      assert_received {:status_broadcast, _, :validating, _}
    end
  end

  describe "same person messaging twice" do
    test "channel incoming resolves the same person_id on both calls" do
      incoming = %Incoming{
        content: "first",
        channel_id: "c1",
        provider: :web,
        person: %{id: 99, full_name: "Alice", team_ids: [3]}
      }

      make_event = fn content ->
        pipeline_event(%{incoming | content: content},
          opts: [
            action: :run_pipeline,
            executor_module: StubPipeline,
            pipeline_opts: [],
            identity_plug: SpyIdentityPlug,
            node_router: SpyNodeRouter
          ]
        )
      end

      Api.handle_event(make_event.("first"), :run_pipeline, nil)
      Api.handle_event(make_event.("second"), :run_pipeline, nil)

      assert_received {:pipeline_called, resolved1, _opts1}
      assert_received {:pipeline_called, resolved2, _opts2}
      assert Incoming.person_id(resolved1) == 99
      assert Incoming.person_id(resolved2) == 99
    end
  end

  describe "system config and MCP action guards" do
    test "system_config_mcp_predefined_catalog returns a map" do
      result =
        Api.handle_event(Event.new(%{}, :agent), :system_config_mcp_predefined_catalog, nil)

      assert is_map(result.response)
    end

    test "system_config_mcp_get_endpoint returns not_found for missing endpoint" do
      id = System.unique_integer([:positive]) * -1

      result =
        Api.handle_event(Event.new(%{id: id}, :agent), :system_config_mcp_get_endpoint, nil)

      assert result.response == {:error, :not_found}
    end

    test "system_config_mcp_change_endpoint returns default changeset attrs for endpoint" do
      unique = System.unique_integer([:positive])

      {:ok, endpoint} =
        MCP.create_mcp_endpoint(%{
          name: "mcp-endpoint-#{unique}",
          type: "remote",
          status: "enabled",
          timeout_ms: 5_000,
          url: "https://example.com/#{unique}"
        })

      result =
        Api.handle_event(
          Event.new(%{endpoint: endpoint}, :agent),
          :system_config_mcp_change_endpoint,
          nil
        )

      assert %Ecto.Changeset{valid?: true, changes: %{} = changes} = result.response
      assert result.response.data.id == endpoint.id
      assert changes == %{}
    end

    test "returns invalid request for malformed MCP system config payloads" do
      invalid_requests = [
        {:system_config_mcp_get_endpoint, %{}},
        {:system_config_mcp_change_endpoint, %{attrs: %{name: "x"}}},
        {:system_config_mcp_filter_endpoints, %{filters: :bad, page: 1, per_page: 20}}
      ]

      Enum.each(invalid_requests, fn {action, request} ->
        result = Api.handle_event(Event.new(request, :agent), action, nil)
        assert result.response == {:error, {:invalid_request, request}}
      end)
    end
  end
end
