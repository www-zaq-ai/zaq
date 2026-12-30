defmodule Zaq.Engine.ApiTest do
  use Zaq.DataCase, async: true

  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Engine.Api
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures

  import Zaq.AccountsFixtures

  setup do
    stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event -> event end)
    :ok
  end

  defmodule StubConversations do
    def finalize_incoming(user_message_id, finalization_token, result, _opts) do
      send(self(), {:finalize_called, user_message_id, finalization_token, result})

      {:ok,
       %{
         conversation_id: "conversation-1",
         user_message_id: user_message_id,
         assistant_message_id: "assistant-1",
         origin: :committed,
         outcome: %{status: :completed, body: result.answer, sources: [], error: false}
       }}
    end

    def persist_message_history(incoming, message) do
      send(self(), {:persist_message_history_called, incoming, message})
      {:ok, %{conversation_id: "conversation-1", message_id: "message-1"}}
    end

    def get_authorized_trace_artifact(artifact_id, user) do
      send(self(), {:trace_artifact_called, artifact_id, user.id})
      {:ok, %{artifact_id: artifact_id, user_id: user.id}}
    end

    def list_conversations(opts), do: {:listed, opts}
    def get_conversation("message-conversation"), do: %{id: "message-conversation"}
    def get_conversation(id), do: {:conversation, id}
    def create_conversation(attrs), do: {:created, attrs}
    def add_message(conversation, attrs), do: {:message_added, conversation, attrs}
    def delete_conversation_by_id(id), do: {:deleted, id}
  end

  defmodule StubConnect do
    def get_active_grant(params), do: {:grant, params}
    def fetch_credential(credential_id), do: {:ok, %{id: credential_id}}
  end

  defmodule StubAIRuntimeCredentials do
    def resolve(credential_id, actor, opts) do
      send(self(), {:resolve_ai_runtime_credential, credential_id, actor, opts})
      {:ok, %{credential: %{id: credential_id}, resolved_credential: :resolved}}
    end
  end

  defmodule StubOAuth do
    def redirect_uri_for(provider), do: "https://example.test/oauth/#{provider}/callback"
  end

  defmodule StubOAuthAttempts do
    def start_global_configuration(credential_id, attrs),
      do: {:ok, %{credential_id: credential_id, attrs: attrs}}
  end

  defmodule StubNotifications do
    def notify_person(person_id, attrs, _opts) do
      send(self(), {:notify_person_called, person_id, attrs})
      {:ok, %{status: :sent, channel: "email:smtp", channel_identifier: "person@example.com"}}
    end

    def notify_users(user_ids, attrs, opts) do
      send(self(), {:notify_users_called, user_ids, attrs, opts})
      {:ok, %{recipient_count: length(user_ids), sent_count: length(user_ids), results: []}}
    end
  end

  defmodule StubPeople do
    def get_person(person_id), do: {:person, person_id}
  end

  defp data_source_watch_attrs(unique) do
    %{
      provider: "google_drive",
      target_source: "data_source/google_drive/api-#{unique}/folder-1",
      target_provider_id: "folder-1",
      target_kind: "collection",
      channel_id: "channel-#{unique}",
      resource_id: "resource-#{unique}",
      checkpoint: "checkpoint-1"
    }
  end

  test "removed exchange action cannot bypass admission" do
    incoming = %Incoming{content: "hi", channel_id: "c1", provider: :web}
    metadata = %{answer: "ok"}

    event =
      Event.new(%{incoming: incoming, metadata: metadata}, :engine,
        opts: [action: :persist_from_incoming, conversations_module: StubConversations]
      )

    result = Api.handle_event(event, :persist_from_incoming, nil)

    assert result.response == {:error, {:unsupported_action, :persist_from_incoming}}
  end

  test "removed exchange action rejects malformed payloads too" do
    event =
      Event.new(%{incoming: :bad, metadata: %{}}, :engine, opts: [action: :persist_from_incoming])

    result = Api.handle_event(event, :persist_from_incoming, nil)

    assert result.response == {:error, {:unsupported_action, :persist_from_incoming}}
  end

  test "finalizes an Agent outcome by its admitted user message" do
    outcome = %{answer: "ok", error: false}

    event =
      Event.new(
        %{
          user_message_id: "user-message-1",
          finalization_token: "finalization-token-1",
          outcome: outcome
        },
        :engine,
        actor: %{kind: :system, subject: "agent-runtime"},
        opts: [action: :finalize_incoming, conversations_module: StubConversations]
      )

    result = Api.handle_event(event, :finalize_incoming, nil)

    assert result.response ==
             {:ok,
              %{
                conversation_id: "conversation-1",
                user_message_id: "user-message-1",
                assistant_message_id: "assistant-1",
                origin: :committed,
                outcome: %{status: :completed, body: "ok", sources: [], error: false}
              }}

    assert_received {:finalize_called, "user-message-1", "finalization-token-1", ^outcome}
  end

  test "rejects finalization without a valid execution actor" do
    event =
      Event.new(%{user_message_id: "user-message-1", outcome: %{}}, :engine,
        opts: [action: :finalize_incoming, conversations_module: StubConversations]
      )

    assert Api.handle_event(event, :finalize_incoming, nil).response ==
             {:error, :missing_execution_actor}
  end

  describe "conversation action" do
    defp conversation_event(request) do
      Event.new(request, :engine,
        opts: [action: :conversation, conversations_module: StubConversations]
      )
    end

    test "routes supported conversation operations" do
      cases = [
        {%{action: :list, opts: [limit: 5]}, {:listed, [limit: 5]}},
        {%{action: :create, attrs: %{channel_type: "bo"}}, {:created, %{channel_type: "bo"}}},
        {%{action: :add_message, conversation: :conversation, attrs: %{role: "assistant"}},
         {:message_added, :conversation, %{role: "assistant"}}},
        {%{
           action: :add_message,
           conversation_id: "message-conversation",
           attrs: %{role: "assistant"}
         }, {:message_added, %{id: "message-conversation"}, %{role: "assistant"}}},
        {%{action: :delete, conversation_id: "c1"}, {:deleted, "c1"}}
      ]

      for {request, expected} <- cases do
        assert Api.handle_event(conversation_event(request), :conversation, nil).response ==
                 expected
      end
    end

    test "rejects malformed conversation operations" do
      request = %{action: :create, attrs: []}

      assert Api.handle_event(conversation_event(request), :conversation, nil).response ==
               {:error, {:invalid_request, request}}
    end

    test "rejects superseded unscoped conversation read actions" do
      for action <- [:get, :get!, :messages] do
        request = %{action: action, conversation_id: "c1", conversation: :conversation}

        assert Api.handle_event(conversation_event(request), :conversation, nil).response ==
                 {:error, {:invalid_request, request}}
      end
    end
  end

  test "handles persist_message_history action" do
    incoming = %Incoming{content: "route", channel_id: "c1", provider: :mattermost}
    message = %{content: "Follow up", role: "assistant"}

    event =
      Event.new(%{incoming: incoming, message: message}, :engine,
        opts: [action: :persist_message_history, conversations_module: StubConversations]
      )

    result = Api.handle_event(event, :persist_message_history, nil)

    assert result.response == {:ok, %{conversation_id: "conversation-1", message_id: "message-1"}}
    assert_received {:persist_message_history_called, ^incoming, ^message}
  end

  test "returns invalid request for malformed persist_message_history payload" do
    event =
      Event.new(%{incoming: :bad, message: %{}}, :engine,
        opts: [action: :persist_message_history]
      )

    result = Api.handle_event(event, :persist_message_history, nil)

    assert result.response == {:error, {:invalid_request, %{incoming: :bad, message: %{}}}}
  end

  test "handles get_message_trace_artifact with a string-key actor user_id" do
    user = user_fixture()
    user_id = user.id
    request = "artifact-719"

    event =
      Event.new(request, :engine,
        actor: %{"user_id" => user.id},
        assigns: %{source: "api"},
        opts: [action: :get_message_trace_artifact, conversations_module: StubConversations]
      )

    result = Api.handle_event(event, :get_message_trace_artifact, nil)

    assert result.response == {:ok, %{artifact_id: request, user_id: user.id}}
    assert_received {:trace_artifact_called, ^request, ^user_id}
    assert result.request == event.request
    assert result.assigns == event.assigns
    assert result.actor == event.actor
    assert result.opts == event.opts
  end

  test "rejects trace artifact requests without an authenticated actor" do
    for actor <- [nil, %{}, %{user_id: nil}, %{"user_id" => nil}, :anonymous] do
      event =
        Event.new("artifact-720", :engine,
          actor: actor,
          opts: [action: :get_message_trace_artifact, conversations_module: StubConversations]
        )

      result = Api.handle_event(event, :get_message_trace_artifact, nil)

      assert result.response == {:error, :unauthorized}
      refute_received {:trace_artifact_called, _, _}
    end
  end

  test "rejects trace artifact requests for a nonexistent atom-key user_id" do
    event =
      Event.new("missing-artifact-user", :engine,
        actor: %{user_id: -1},
        opts: [action: :get_message_trace_artifact, conversations_module: StubConversations]
      )

    result = Api.handle_event(event, :get_message_trace_artifact, nil)

    assert result.response == {:error, :unauthorized}
    refute_received {:trace_artifact_called, _, _}
  end

  test "handles people_command action" do
    event =
      Event.new(%{op: :list_teams, params: %{}}, :engine, opts: [action: :people_command])

    result = Api.handle_event(event, :people_command, nil)

    assert match?({:ok, _}, result.response)
  end

  test "returns invalid request for malformed people_command payload" do
    event = Event.new(%{op: "bad", params: %{}}, :engine, opts: [action: :people_command])
    result = Api.handle_event(event, :people_command, nil)

    assert result.response == {:error, {:invalid_request, %{op: "bad", params: %{}}}}
  end

  test "handles get_person action" do
    event =
      Event.new(%{person_id: 123}, :engine,
        opts: [action: :get_person, people_module: StubPeople]
      )

    result = Api.handle_event(event, :get_person, nil)

    assert result.response == {:person, 123}
  end

  test "handles notify_person action" do
    event =
      Event.new(
        %{person_id: 123, subject: "Hello", message: "Body"},
        :engine,
        opts: [action: :notify_person, notifications_module: StubNotifications]
      )

    result = Api.handle_event(event, :notify_person, nil)

    assert result.response ==
             {:ok,
              %{status: :sent, channel: "email:smtp", channel_identifier: "person@example.com"}}

    assert_received {:notify_person_called, 123, %{subject: "Hello", message: "Body"}}
  end

  test "returns invalid request for malformed notify_person payload" do
    event = Event.new(%{person_id: 123, subject: "Hello"}, :engine)
    result = Api.handle_event(event, :notify_person, nil)

    assert result.response ==
             {:error, {:invalid_request, %{person_id: 123, subject: "Hello"}}}
  end

  test "handles notify_users action" do
    event =
      Event.new(
        %{user_ids: [1, 2], subject: "Hello", message: "Body"},
        :engine,
        actor: %{person: %{id: 10, team_ids: [20]}},
        opts: [
          action: :notify_users,
          notifications_module: StubNotifications,
          skip_permissions: true,
          person_id: 99
        ]
      )

    result = Api.handle_event(event, :notify_users, nil)

    assert result.response == {:ok, %{recipient_count: 2, sent_count: 2, results: []}}

    assert_received {:notify_users_called, [1, 2], %{subject: "Hello", message: "Body"}, opts}
    assert opts[:actor] == %{person: %{id: 10, team_ids: [20]}}
    assert opts[:skip_permissions] == true
    refute Keyword.has_key?(opts, :person_id)
  end

  test "returns invalid request for non-integer notify_users ids" do
    event =
      Event.new(%{user_ids: ["not-an-id"], subject: "Hello", message: "Body"}, :engine,
        opts: [action: :notify_users, notifications_module: StubNotifications]
      )

    result = Api.handle_event(event, :notify_users, nil)

    assert result.response ==
             {:error,
              {:invalid_request, %{user_ids: ["not-an-id"], subject: "Hello", message: "Body"}}}

    refute_received {:notify_users_called, _, _, _}
  end

  test "returns invalid request for malformed notify_users payload" do
    event = Event.new(%{user_ids: [1], subject: "Hello"}, :engine)
    result = Api.handle_event(event, :notify_users, nil)

    assert result.response == {:error, {:invalid_request, %{user_ids: [1], subject: "Hello"}}}
  end

  test "delegates invoke to shared helper" do
    event = Event.new(%{module: String, function: :upcase, args: ["hi"]}, :engine)
    result = Api.handle_event(event, :invoke, nil)

    assert result.response == "HI"
  end

  test "handles noop action by returning event unchanged" do
    event = Event.new(%{marker: 1}, :engine, opts: [action: :noop])

    result = Api.handle_event(event, :noop, nil)

    assert result == event
    assert result.request == %{marker: 1}
    assert result.response == event.response
  end

  test "sets and clears a global fallback through the explicit write operation" do
    agent = insert_agent!()

    event =
      Event.new(
        %{
          operation: :upsert_fallback,
          rules: [%{routing_mode: :agent, configured_agent_id: agent.id}]
        },
        :engine,
        opts: [
          action: :upsert_incoming_message_routing_rules,
          confidential: true,
          skip_permissions: true
        ]
      )

    assert %{response: {:ok, %{count: 1}}} =
             Api.handle_event(event, :upsert_incoming_message_routing_rules, %{})

    assert %{routing_mode: :agent, configured_agent_id: configured_agent_id} =
             IncomingMessageRouting.get_rule(%{})

    assert configured_agent_id == agent.id

    clear = %{event | request: %{operation: :upsert_fallback, rules: [%{routing_mode: :clear}]}}

    assert %{response: {:ok, %{results: [%{status: "deleted"}]}}} =
             Api.handle_event(clear, :upsert_incoming_message_routing_rules, %{})

    assert IncomingMessageRouting.get_rule(%{}) == nil
  end

  test "returns invalid request for an incoming route with a non-Incoming request" do
    request = %{content: "not an incoming struct"}
    event = Event.new(request, :engine, assigns: %{source: "route"}, opts: [marker: 64])

    result = Api.handle_event(event, :route_incoming_message, nil)

    assert result.response == {:error, {:invalid_request, request}}
    assert result == %{event | response: {:error, {:invalid_request, request}}}
  end

  test "rejects routing writes without an explicit operation" do
    request = %{rules: [%{routing_mode: :none}]}
    event = Event.new(request, :engine, assigns: %{source: "routing"})

    result = Api.handle_event(event, :upsert_incoming_message_routing_rules, %{})

    assert result == %{event | response: {:error, :invalid_routing_request}}
    assert IncomingMessageRouting.get_rule(%{}) == nil
  end

  test "invalid scoped routing operations cannot fall through to a global write" do
    agent = insert_agent!()
    rules = [%{routing_mode: :agent, configured_agent_id: agent.id}]

    for operation <- [
          %{operation: "replace_scope"},
          %{"operation" => :replace_scope},
          %{operation: :unknown},
          %{:operation => :replace_scope, "operation" => :upsert_fallback},
          %{operation: nil},
          %{}
        ] do
      request = Map.merge(operation, %{scope: %{}, revision: "invalid", rules: rules})
      event = Event.new(request, :engine)

      assert %{response: {:error, _}} =
               Api.handle_event(event, :upsert_incoming_message_routing_rules, %{})

      assert IncomingMessageRouting.list_rules(%{}) == []
    end
  end

  test "fallback writes need explicit authorization and reject malformed coordinates atomically" do
    agent = insert_agent!()
    rule = %{routing_mode: :agent, configured_agent_id: agent.id}
    request = %{"operation" => "upsert_fallback", "rules" => [rule]}

    dispatch = fn request, opts ->
      request
      |> Event.new(:engine, opts: opts)
      |> Api.handle_event(:upsert_incoming_message_routing_rules, %{})
      |> Map.fetch!(:response)
    end

    assert {:error, :unauthorized} = dispatch.(request, confidential: true)

    assert {:error, :invalid_routing_scope} =
             dispatch.(%{request | "rules" => [rule, Map.put(rule, :person_id, "invalid")]},
               confidential: true,
               skip_permissions: true
             )

    assert {:error, :invalid_routing_request} =
             dispatch.(Map.put(request, "scope", %{}), confidential: true, skip_permissions: true)

    assert IncomingMessageRouting.list_rules(%{}) == []

    assert {:ok, %{results: [%{status: "upserted"}]}} =
             dispatch.(request, confidential: true, skip_permissions: true)

    assert %{configured_agent_id: id} = IncomingMessageRouting.get_rule(%{})
    assert id == agent.id
  end

  test "a later ineligible destination rolls back the entire fallback batch" do
    agent =
      insert_agent!()
      |> Ecto.Changeset.change(conversation_enabled: false)
      |> Repo.update!()

    event =
      Event.new(
        %{
          operation: :upsert_fallback,
          rules: [
            %{routing_mode: :none},
            %{routing_mode: :agent, configured_agent_id: agent.id}
          ]
        },
        :engine,
        opts: [confidential: true, skip_permissions: true]
      )

    assert %{response: {:error, %{configured_agent_id: ["must be conversation-enabled"]}}} =
             Api.handle_event(event, :upsert_incoming_message_routing_rules, %{})

    assert IncomingMessageRouting.get_rule(%{}) == nil
  end

  test "only the trusted provisioner can initialize a global fallback" do
    agent = insert_agent!()
    request = %{operation: :insert_if_absent, configured_agent_id: agent.id}
    event = Event.new(request, :engine, opts: [confidential: true, skip_permissions: true])
    dispatch = &Api.handle_event(&1, :upsert_incoming_message_routing_rules, %{})

    assert %{response: {:error, :unauthorized}} = dispatch.(event)
    assert IncomingMessageRouting.get_rule(%{}) == nil

    event = %{event | actor: %{kind: :system, subject: "user-portal-provisioner"}}
    assert %{response: {:ok, %{results: [%{status: "inserted"}]}}} = dispatch.(event)
    assert %{response: {:ok, %{results: [%{status: "noop"}]}}} = dispatch.(event)
  end

  test "returns unsupported action" do
    event = Event.new(%{}, :engine)
    result = Api.handle_event(event, :unknown, nil)

    assert result.response == {:error, {:unsupported_action, :unknown}}
  end

  describe "rate_message action" do
    defmodule StubRatingConversations do
      def rate_message_by_id(message_id, rater_attrs) do
        {:ok, {:by_id, message_id, rater_attrs}}
      end

      def rate_message_by_source(reference, rater_attrs) do
        {:ok, {:by_source, reference, rater_attrs}}
      end
    end

    defp rate_event(request) do
      Event.new(request, :engine,
        opts: [action: :rate_message, conversations_module: StubRatingConversations]
      )
    end

    test "routes an {:id, uuid} reference to rate_message_by_id/2" do
      attrs = %{user_id: 7, rating: 5}
      event = rate_event(%{message_ref: {:id, "uuid-1"}, rater_attrs: attrs})

      result = Api.handle_event(event, :rate_message, nil)

      assert result.response == {:ok, {:by_id, "uuid-1", attrs}}
    end

    test "routes a scoped source reference to the canonical rating owner" do
      attrs = %{channel_user_id: "user-123", rating: 1}

      reference = %{
        provider: "telegram",
        channel_config_id: 1,
        channel_id: "chat",
        source_scope: "chat",
        message_id: "post-1"
      }

      event = rate_event(%{message_ref: {:source, reference}, rater_attrs: attrs})

      result = Api.handle_event(event, :rate_message, nil)

      assert result.response == {:ok, {:by_source, reference, attrs}}
    end

    test "the action carries no reaction vocabulary" do
      # A reaction-shaped request must not be accepted: Channels maps emoji to a
      # rating before dispatch, so the engine only ever sees a rating.
      event = rate_event(%{reaction: %{message_id: "post-1", rating: 5}})

      result = Api.handle_event(event, :rate_message, nil)

      assert {:error, {:invalid_request, _}} = result.response
    end

    test "rejects a smuggled message_id in rater_attrs" do
      for attrs <- [%{rating: 5, message_id: "other"}, %{"message_id" => "other", rating: 5}] do
        event = rate_event(%{message_ref: {:id, "uuid-1"}, rater_attrs: attrs})

        result = Api.handle_event(event, :rate_message, nil)

        assert {:error, {:invalid_request, %{rater_attrs: ^attrs}}} = result.response
      end
    end

    test "rejects an unrecognized message reference" do
      event = rate_event(%{message_ref: "post-1", rater_attrs: %{rating: 5}})

      result = Api.handle_event(event, :rate_message, nil)

      assert result.response == {:error, {:invalid_request, %{message_ref: "post-1"}}}
    end

    test "rejects a non-map rater_attrs" do
      event = rate_event(%{message_ref: {:id, "uuid-1"}, rater_attrs: [rating: 5]})

      result = Api.handle_event(event, :rate_message, nil)

      assert {:error, {:invalid_request, _}} = result.response
    end

    test "the reaction-specific action no longer exists" do
      event = Event.new(%{reaction: %{}}, :engine)

      result = Api.handle_event(event, :rate_message_from_reaction, nil)

      assert result.response == {:error, {:unsupported_action, :rate_message_from_reaction}}
    end
  end

  test "handles connect_get_active_grant action" do
    params = %{provider: "google_drive", resource_type: "data_source", resource_id: 1}
    event = Event.new(params, :engine, opts: [connect_module: StubConnect])

    result = Api.handle_event(event, :connect_get_active_grant, nil)

    assert result.response == {:grant, params}
  end

  test "credential listing never exposes private credentials through filters or options" do
    {:ok, shared} =
      Connect.create_credential(%{provider: "example", name: "shared", auth_kind: "api_key"})

    %{credential_id: private} = runtime_binding()

    for filters <- [%{}, %{metadata: %{}}, %{access_scope: "linked_device"}] do
      result =
        runtime_event(:connect_list_credentials, %{filters: filters}) |> NodeRouter.dispatch()

      assert Enum.any?(result.response, &(&1.id == shared.id))
      refute Enum.any?(result.response, &(&1.id == private))
    end
  end

  test "runtime reads, replacements and deletion require confidential dispatch, actor, scope and binding" do
    binding = runtime_binding()
    other = runtime_binding()
    read = runtime_event(:resolve_runtime_credential, binding)
    update = Map.put(binding, :value, "updated")
    write = runtime_event(:connect_save_credential_configuration, update)
    delete = runtime_event(:connect_delete_credential_configuration, binding)

    for event <- [read, write, delete] do
      for denied <- [
            %{event | actor: nil},
            %{event | actor: %{kind: :system, subject: "other"}},
            %{event | opts: Keyword.delete(event.opts, :confidential)},
            %{event | opts: Keyword.delete(event.opts, :credential_access)},
            %{event | request: %{event.request | credential_id: other.credential_id}},
            %{event | request: %{event.request | connector_id: other.connector_id}}
          ] do
        assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(denied)
      end

      for scope <- ["other", "shared", "extension"] do
        opts = Keyword.put(event.opts, :credential_access, access_scopes: [scope])
        assert NodeRouter.dispatch(%{event | opts: opts}).response == {:error, :unauthorized}
      end
    end

    assert {:ok, "original"} = NodeRouter.dispatch(read).response
    assert :ok = NodeRouter.dispatch(write).response
    assert {:ok, "updated"} = NodeRouter.dispatch(read).response

    config = ChannelConfig.get(binding.connector_id)
    copied = ChannelConfig.get(other.connector_id).settings["connect"]

    Repo.update!(
      Ecto.Changeset.change(config, settings: Map.put(config.settings, "connect", copied))
    )

    for event <- [read, write, delete] do
      request = %{event.request | credential_id: other.credential_id}
      assert NodeRouter.dispatch(%{event | request: request}).response == {:error, :unauthorized}
    end
  end

  test "only the bound cleanup action can remove a private device credential and retries succeed" do
    binding = runtime_binding()
    id = binding.credential_id
    grant = Repo.get_by!(Connect.Grant, credential_id: id)
    request = %{credential_id: id, grant_id: grant.id}
    legacy = runtime_event(:system_config_connect_delete_grant, request)
    assert {:error, :not_found} = NodeRouter.dispatch(legacy).response
    assert Repo.get(Connect.Grant, grant.id)

    delete = runtime_event(:connect_delete_credential_configuration, binding)
    assert %{request: nil, response: :ok} = NodeRouter.dispatch(delete)
    refute Repo.get(Connect.Grant, grant.id)
    refute Repo.get(Connect.Credential, id)
    assert %{request: nil, response: :ok} = NodeRouter.dispatch(delete)
  end

  test "only archive cleanup can recover the profile ID after the credential has been cleared" do
    binding = runtime_binding()
    lookup = runtime_event(:resolve_runtime_credential, Map.put(binding, :projection, :binding))
    assert {:ok, binding.credential_id} == NodeRouter.dispatch(lookup).response

    delete = runtime_event(:connect_delete_credential_configuration, binding)
    assert :ok = NodeRouter.dispatch(delete).response
    assert {:error, :storage_unavailable} = NodeRouter.dispatch(lookup).response

    {:ok, admin} =
      Zaq.Accounts.change_password(super_admin_fixture(), %{password: "StrongPass1!"})

    actor = %{provider: "bo", user_id: admin.id}
    assert {:ok, binding.credential_id} == NodeRouter.dispatch(%{lookup | actor: actor}).response
    assert :ok = NodeRouter.dispatch(%{delete | actor: actor}).response
  end

  test "cleanup rejects a shared credential even when its ID is stored on the connector" do
    binding = runtime_binding()
    config = ChannelConfig.get(binding.connector_id)

    {:ok, shared} =
      Connect.create_credential(%{
        provider: config.provider,
        name: "shared",
        auth_kind: "api_key"
      })

    settings = put_in(config.settings, ["connect", "credential_id"], to_string(shared.id))
    Repo.update!(Ecto.Changeset.change(config, settings: settings))

    delete =
      runtime_event(:connect_delete_credential_configuration, %{
        binding
        | credential_id: shared.id
      })

    assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(delete)
    assert Repo.get(Connect.Credential, shared.id)
  end

  defp runtime_event(action, request) do
    Event.new(request, :engine,
      actor: %{kind: :system, subject: "channel-runtime"},
      opts: [
        action: action,
        confidential: true,
        credential_access: [access_scopes: ["linked_device"]]
      ]
    )
  end

  defp runtime_binding do
    attempt = Ecto.UUID.generate()
    name = "linked_device:whatsapp:#{attempt}"

    attrs = %{
      provider: "whatsapp",
      name: name,
      auth_kind: "api_key",
      request_format: "raw",
      secret_binding: :grant
    }

    key = {:replace, %{api_key: "original"}}

    {:ok, %{credential_id: id}} =
      Connect.save_credential_configuration(nil, attrs, key, access_scope: "linked_device")

    settings = %{
      "connect" => %{"credential_id" => to_string(id)},
      "pairing_attempt_id" => attempt
    }

    config =
      channel_config_fixture(%{provider: "whatsapp", kind: "retrieval", settings: settings})

    %{credential_id: id, connector_id: config.id}
  end

  test "handles connect_fetch_credential action" do
    event = Event.new(%{credential_id: 42}, :engine, opts: [connect_module: StubConnect])

    result = Api.handle_event(event, :connect_fetch_credential, nil)

    assert result.response == {:ok, %{id: 42}}
  end

  test "lists public OAuth behaviours without exposing implementation modules" do
    result = Api.handle_event(Event.new(%{}, :engine), :connect_oauth_behaviours, nil)

    assert Enum.map(result.response, & &1.id) == ["standard", "openai_chatgpt_codex"]
    assert Enum.all?(result.response, &(is_binary(&1.title) and is_binary(&1.description)))
    refute Enum.any?(result.response, &Map.has_key?(&1, :module))
  end

  test "handles connect_oauth_redirect_uri_for action" do
    event =
      Event.new(%{provider: "google_drive"}, :engine, opts: [connect_oauth_module: StubOAuth])

    result = Api.handle_event(event, :connect_oauth_redirect_uri_for, nil)

    assert result.response == "https://example.test/oauth/google_drive/callback"
  end

  test "returns invalid request for get_person with no person_id" do
    result = Api.handle_event(Event.new(%{}, :engine), :get_person, nil)
    assert result.response == {:error, {:invalid_request, %{}}}
  end

  test "returns invalid request for connect_create_credential with non-map attrs" do
    result = Api.handle_event(Event.new(%{attrs: :bad}, :engine), :connect_create_credential, nil)
    assert result.response == {:error, {:invalid_request, %{attrs: :bad}}}
  end

  test "handles connect_issue_grant with valid attrs map" do
    unique = System.unique_integer([:positive])

    {:ok, credential} =
      Connect.create_credential(%{
        name: "Api Test #{unique}",
        provider: "google_drive",
        auth_kind: "api_key",
        request_format: "raw",
        user_level: false,
        metadata: %{},
        api_key: "shared-token"
      })

    attrs = %{
      credential_id: credential.id,
      resource_type: "data_source",
      resource_id: "42",
      owner_type: "org",
      metadata: %{}
    }

    event = Event.new(%{attrs: attrs}, :engine)

    result = Api.handle_event(event, :connect_issue_grant, nil)

    assert {:ok, grant} = result.response
    assert grant.credential_id == credential.id
    assert grant.provider == "google_drive"
  end

  test "returns invalid request for connect_issue_grant when attrs is not map" do
    request = %{attrs: :bad}
    event = Event.new(request, :engine)

    result = Api.handle_event(event, :connect_issue_grant, nil)

    assert result.response == {:error, {:invalid_request, request}}
  end

  test "handles connect_update_grant_token_cache with valid grant and token_payload map" do
    unique = System.unique_integer([:positive])

    {:ok, credential} =
      Connect.create_credential(%{
        name: "JWT Test #{unique}",
        provider: "google_drive",
        auth_kind: "jwt_bearer",
        request_format: "bearer",
        user_level: false,
        metadata: %{"auth_profile_id" => "service_account"},
        issuer: "svc@example.iam.gserviceaccount.com",
        private_key: "private-key",
        key_id: "kid-1",
        scopes: ["https://www.googleapis.com/auth/drive.readonly"]
      })

    {:ok, grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        resource_type: "data_source",
        resource_id: "42",
        owner_type: "org",
        owner_id: nil,
        metadata: %{"auth_profile_id" => "service_account"},
        scopes: credential.scopes
      })

    token_payload = %{
      access_token: "new-token",
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    }

    event = Event.new(%{grant: grant, token_payload: token_payload}, :engine)

    result = Api.handle_event(event, :connect_update_grant_token_cache, nil)

    assert {:ok, updated_grant} = result.response
    assert updated_grant.id == grant.id
    assert updated_grant.access_token == "new-token"
  end

  test "returns invalid request for connect_update_grant_token_cache when token_payload is not map" do
    request = %{grant: %{}, token_payload: :bad}
    event = Event.new(request, :engine)

    result = Api.handle_event(event, :connect_update_grant_token_cache, nil)

    assert result.response == {:error, {:invalid_request, request}}
  end

  test "returns invalid request for connect_list_grants with non-map filters" do
    result = Api.handle_event(Event.new(%{filters: :bad}, :engine), :connect_list_grants, nil)
    assert result.response == {:error, {:invalid_request, %{filters: :bad}}}
  end

  test "returns invalid request for connect_oauth_build_authorize_url with non-map context" do
    result =
      Api.handle_event(
        Event.new(%{credential: %{}, context: :bad}, :engine),
        :connect_oauth_build_authorize_url,
        nil
      )

    assert result.response == {:error, {:invalid_request, %{credential: %{}, context: :bad}}}
  end

  test "starts canonical global OAuth configuration through the explicit Engine action" do
    event =
      Event.new(%{credential_id: 42, attrs: %{client_id: "client"}}, :engine,
        opts: [connect_oauth_attempts_module: StubOAuthAttempts]
      )

    result = Api.handle_event(event, :connect_oauth_start_global_configuration, nil)

    assert result.response == {:ok, %{credential_id: 42, attrs: %{client_id: "client"}}}
  end

  test "rejects malformed canonical global OAuth configuration requests" do
    request = %{credential_id: "42", attrs: %{}}

    result =
      Api.handle_event(
        Event.new(request, :engine),
        :connect_oauth_start_global_configuration,
        nil
      )

    assert result.response == {:error, {:invalid_request, request}}
  end

  test "returns not_found for system_config_get_ai_provider_credential_bang with unknown id" do
    result =
      Api.handle_event(
        Event.new(%{id: 0}, :engine),
        :system_config_get_ai_provider_credential_bang,
        nil
      )

    assert result.response == {:error, :not_found}
  end

  describe "resolve_ai_runtime_credential action" do
    test "requires a confidential event" do
      event =
        Event.new(%{credential_id: 42}, :engine,
          actor: %{kind: :system, subject: "api-test"},
          opts: [ai_runtime_credentials_module: StubAIRuntimeCredentials]
        )

      assert Api.handle_event(event, :resolve_ai_runtime_credential, nil).response ==
               {:error, :confidential_event_required}

      refute_received {:resolve_ai_runtime_credential, _, _, _}
    end

    test "passes the trusted event actor to the Engine resolver" do
      actor = %{kind: :system, subject: "api-test"}

      event =
        Event.new(%{credential_id: 42}, :engine,
          actor: actor,
          opts: [
            action: :resolve_ai_runtime_credential,
            confidential: true,
            ai_runtime_credentials_module: StubAIRuntimeCredentials
          ]
        )

      result = Api.handle_event(event, :resolve_ai_runtime_credential, nil)

      assert result.response ==
               {:ok, %{credential: %{id: 42}, resolved_credential: :resolved}}

      assert_received {:resolve_ai_runtime_credential, 42, ^actor, opts}
      assert opts[:confidential] == true
    end

    test "rejects malformed requests before credential resolution" do
      event =
        Event.new(%{credential_id: nil}, :engine,
          actor: %{kind: :system, subject: "api-test"},
          opts: [
            confidential: true,
            ai_runtime_credentials_module: StubAIRuntimeCredentials
          ]
        )

      assert Api.handle_event(event, :resolve_ai_runtime_credential, nil).response ==
               {:error, {:invalid_request, %{credential_id: nil}}}

      refute_received {:resolve_ai_runtime_credential, _, _, _}
    end

    test "rejects missing trusted actor before credential resolution" do
      event =
        Event.new(%{credential_id: 42}, :engine,
          opts: [
            confidential: true,
            ai_runtime_credentials_module: StubAIRuntimeCredentials
          ]
        )

      assert Api.handle_event(event, :resolve_ai_runtime_credential, nil).response ==
               {:error, :missing_execution_actor}

      refute_received {:resolve_ai_runtime_credential, _, _, _}
    end
  end

  test "returns invalid request for malformed connect payloads" do
    assert Api.handle_event(Event.new("bad", :engine), :connect_get_active_grant, nil).response ==
             {:error, {:invalid_request, "bad"}}

    assert Api.handle_event(Event.new(%{}, :engine), :connect_fetch_credential, nil).response ==
             {:error, {:invalid_request, %{}}}

    assert Api.handle_event(Event.new(%{}, :engine), :connect_oauth_redirect_uri_for, nil).response ==
             {:error, {:invalid_request, %{}}}
  end

  test "handles data source watch channel API actions" do
    unique = System.unique_integer([:positive])

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Google Drive #{unique}",
        provider: "google_drive",
        kind: "data_source",
        settings: %{}
      })
      |> Repo.insert!()

    attrs = data_source_watch_attrs(unique) |> Map.put(:config_id, config.id)

    upsert_result =
      Api.handle_event(Event.new(attrs, :engine), :upsert_data_source_watch_channel, nil)

    assert {:ok, watch_channel} = upsert_result.response
    assert watch_channel.channel_id == attrs.channel_id

    resolve_request = %{
      provider: attrs.provider,
      channel_id: attrs.channel_id,
      resource_id: attrs.resource_id
    }

    resolve_result =
      Api.handle_event(
        Event.new(resolve_request, :engine),
        :resolve_data_source_watch_channel,
        nil
      )

    assert {:ok, resolved_watch_channel} = resolve_result.response
    assert resolved_watch_channel.id == watch_channel.id

    assert Api.handle_event(
             Event.new(%{watch_channel_id: -1, checkpoint: "checkpoint-1"}, :engine),
             :process_data_source_watch_changes,
             nil
           ).response == {:error, :watch_channel_not_found}

    error_result =
      Api.handle_event(
        Event.new(%{watch_channel_id: watch_channel.id, reason: :provider_failed}, :engine),
        :mark_data_source_watch_channel_error,
        nil
      )

    assert {:ok, errored_watch_channel} = error_result.response
    assert errored_watch_channel.status == "error"
    assert errored_watch_channel.last_error == ":provider_failed"

    {:ok, _} = Repo.update(Ecto.Changeset.change(errored_watch_channel, last_error: nil))

    stopped_result =
      Api.handle_event(
        Event.new(%{watch_channel_id: watch_channel.id}, :engine),
        :mark_data_source_watch_channel_stopped,
        nil
      )

    assert {:ok, stopped_watch_channel} = stopped_result.response
    assert stopped_watch_channel.status == "stopped"
    assert stopped_watch_channel.last_error == nil
  end

  test "returns invalid request for malformed data source watch channel payloads" do
    invalid_cases = [
      {:upsert_data_source_watch_channel, :bad},
      {:resolve_data_source_watch_channel, :bad},
      {:process_data_source_watch_changes, :bad},
      {:mark_data_source_watch_channel_error, %{watch_channel_id: 1}},
      {:mark_data_source_watch_channel_stopped, %{}}
    ]

    Enum.each(invalid_cases, fn {action, request} ->
      result = Api.handle_event(Event.new(request, :engine), action, nil)
      assert result.response == {:error, {:invalid_request, request}}
    end)
  end

  describe "handle_event/3 — :workflow events" do
    alias Zaq.Accounts.People
    alias Zaq.Permissions

    @source_event %{
      "request" => nil,
      "assigns" => %{"trigger_type" => "manual"},
      "trace_id" => "api-test-trace"
    }
    @ok_module "Zaq.Engine.Workflows.Test.OkAction"
    @hitl_module "Zaq.Engine.Workflows.Steps.HumanInTheLoop"

    defp api_hitl_workflow do
      {:ok, wf} =
        Workflows.create_workflow(%{
          name: "api-hitl-#{System.unique_integer()}",
          status: "active",
          nodes: [
            %{name: "step_a", type: "action", module: @ok_module, params: %{}, index: 0},
            %{name: "hitl", type: "action", module: @hitl_module, params: %{}, index: 1}
          ],
          edges: [%{from: "step_a", to: "hitl"}]
        })

      wf
    end

    defp create_waiting_run do
      wf = api_hitl_workflow()
      {:ok, run} = Workflows.create_run(wf, @source_event)
      {:ok, waiting_run} = Workflows.start_run(run)
      assert waiting_run.status == "waiting"
      approval = Workflows.get_pending_approval(waiting_run.id)
      %{run: waiting_run, wf: wf, approval: approval}
    end

    defp dispatch_review(request, actor, opts \\ []) do
      event = Event.new(request, :engine, actor: actor, opts: [confidential: true] ++ opts)
      Api.handle_event(event, :workflow, nil).response
    end

    defp bo_reviewer do
      user = user_fixture()
      {:ok, user} = Zaq.Accounts.change_password(user, %{password: "StrongPass1!"})
      %{provider: "bo", user_id: user.id}
    end

    for {action, status, attrs} <- [
          {"run.approve", "completed", %{decision: %{"notes" => "looks good"}}},
          {"run.reject", "failed", %{reason: "not approved"}}
        ] do
      @tag review_action: action, expected_status: status, review_attrs: attrs
      test "#{action} accepts an authenticated Back Office actor with skip_permissions",
           context do
        %{run: run, approval: approval} = create_waiting_run()

        request =
          Map.merge(context.review_attrs, %{
            action: context.review_action,
            run_id: run.id,
            approval_id: approval.id
          })

        assert {:ok, decided_run} =
                 dispatch_review(request, bo_reviewer(), skip_permissions: true)

        assert decided_run.status == context.expected_status
      end

      @tag review_action: action
      test "#{action} denies missing and unknown actors", %{review_action: action} do
        %{run: run, approval: approval} = create_waiting_run()
        request = %{action: action, run_id: run.id, approval_id: approval.id}

        assert {:error, :unauthorized} = dispatch_review(request, nil)
        assert {:error, :unauthorized} = dispatch_review(request, %{person: %{id: -1}})
        assert Workflows.get_pending_approval(run.id).id == approval.id
      end

      @tag review_action: action, expected_status: status, review_attrs: attrs
      test "#{action} accepts a person with run permission", context do
        %{run: run, wf: workflow, approval: approval} = create_waiting_run()
        unique = System.unique_integer([:positive])

        {:ok, person} =
          People.create_person(%{
            full_name: "Reviewer #{unique}",
            email: "reviewer#{unique}@test.com"
          })

        assert {:ok, _} =
                 Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

        request =
          Map.merge(context.review_attrs, %{
            action: context.review_action,
            run_id: run.id,
            approval_id: approval.id
          })

        assert {:ok, decided_run} = dispatch_review(request, %{person: %{id: person.id}})
        assert decided_run.status == context.expected_status
      end
    end

    test "review requires a confidential event with a valid approval ID" do
      %{run: run, approval: approval} = create_waiting_run()
      actor = bo_reviewer()
      request = %{action: "run.approve", run_id: run.id, approval_id: approval.id}
      event = Event.new(request, :engine, actor: actor, opts: [skip_permissions: true])

      assert Api.handle_event(event, :workflow, nil).response == {:error, :unauthorized}

      for invalid_request <- [Map.delete(request, :approval_id), %{request | approval_id: "bad"}] do
        assert {:error, :invalid_approval_id} =
                 dispatch_review(invalid_request, actor, skip_permissions: true)
      end

      assert Workflows.get_pending_approval(run.id).id == approval.id
    end

    test "unknown action passes through event unchanged" do
      request = %{action: "unknown.action", run_id: "whatever"}
      event = Event.new(request, :engine)
      result = Api.handle_event(event, :workflow, nil)
      assert result.response == nil
    end

    test "missing run_id returns invalid_request" do
      request = %{action: "run.approve", approval_id: Ecto.UUID.generate()}
      assert {:error, {:invalid_request, _}} = dispatch_review(request, bo_reviewer())
    end
  end

  test "returns invalid request for system config actions requiring maps" do
    invalid_cases = [
      {:system_config_get_ai_provider_credential, %{}},
      {:system_config_get_ai_provider_credential_bang, %{}},
      {:system_config_change_ai_provider_credential, %{credential: %{id: 1}, attrs: :bad}},
      {:system_config_create_ai_provider_credential, %{attrs: :bad}},
      {:system_config_update_ai_provider_credential, %{credential: %{id: 1}, attrs: :bad}},
      {:system_config_delete_ai_provider_credential, %{}},
      {:system_config_save_outbound_http_policy, %{}},
      {:system_config_get_http_credential_provider_bang, %{}},
      {:system_config_change_http_credential_provider, %{provider: :test, attrs: :bad}},
      {:system_config_create_http_credential_provider, %{attrs: :bad}},
      {:system_config_update_http_credential_provider, %{provider: :test, attrs: :bad}},
      {:system_config_delete_http_credential_provider, %{}},
      {:system_config_save_telemetry_config, %{}},
      {:system_config_save_embedding_config, %{}},
      {:system_config_save_retrieval_config, "bad"},
      {:system_config_save_image_to_text_config, %{}},
      {:system_config_connect_change_credential, %{credential: %{id: 1}, attrs: :bad}},
      {:system_config_connect_update_credential, %{credential: %{id: 1}, attrs: :bad}},
      {:system_config_connect_list_grants, %{}},
      {:system_config_connect_next_refresh_jobs_for_grants, %{grants: :bad}},
      {:system_config_connect_delete_grant, %{}},
      {:system_config_connect_schedule_refresh, %{}},
      {:system_config_set_global_base_url, %{}},
      {:system_config_set_system_language, %{}},
      {:system_config_set_system_timezone, %{}},
      {:system_config_save_skill_resource_config, %{}}
    ]

    Enum.each(invalid_cases, fn {action, request} ->
      result = Api.handle_event(Event.new(request, :engine), action, nil)
      assert result.response == {:error, {:invalid_request, request}}
    end)
  end

  test "engine API gets and saves skill resource config" do
    save =
      Api.handle_event(
        Event.new(%{attrs: %{provider: "disk", config_id: "7", folder_id: "skills"}}, :engine),
        :system_config_save_skill_resource_config,
        nil
      )

    assert {:ok, %{provider: "disk", config_id: 7, folder_id: "skills"}} = save.response

    get =
      Api.handle_event(
        Event.new(%{}, :engine),
        :system_config_get_skill_resource_config,
        nil
      )

    assert %{provider: "disk", config_id: 7, folder_id: "skills"} = get.response
  end

  test "engine API lists enabled data source configs for skill resources" do
    enabled = channel_config_fixture(%{name: "Enabled Disk", provider: "disk", enabled: true})

    _disabled =
      channel_config_fixture(%{name: "Disabled Drive", provider: "google_drive", enabled: false})

    _retrieval =
      channel_config_fixture(%{
        name: "Mattermost",
        provider: "mattermost",
        kind: "retrieval",
        url: "https://mattermost.example",
        token: "token"
      })

    result =
      Api.handle_event(
        Event.new(%{}, :engine),
        :system_config_list_skill_resource_data_sources,
        nil
      )

    assert {:ok, configs} = result.response
    assert Enum.map(configs, & &1.id) == [enabled.id]
  end

  defp channel_config_fixture(attrs) do
    attrs =
      Map.merge(
        %{
          name: "Data Source #{System.unique_integer([:positive])}",
          provider: "disk",
          kind: "data_source",
          enabled: true,
          url: "",
          token: "",
          settings: %{"volumes" => [%{"name" => "default", "path" => "tmp"}]}
        },
        attrs
      )

    {:ok, config} =
      %ChannelConfig{}
      |> ChannelConfig.changeset(attrs)
      |> Repo.insert()

    config
  end

  # --- :trigger handler ---

  @valid_node %{
    name: "step",
    type: "action",
    module: "Zaq.Engine.Workflows.Test.InboxWithResults",
    params: %{},
    index: 0
  }

  defp make_workflow(name \\ "W", status \\ "draft") do
    {:ok, w} =
      Workflows.create_workflow(%{name: name, status: status, nodes: [@valid_node], edges: []})

    w
  end

  defp make_trigger(event_name \\ "test.event") do
    {:ok, t} = Workflows.create_trigger(%{event_name: event_name})
    t
  end

  describe "handle_event/3 :trigger" do
    test "list_with_runs returns all triggers" do
      make_trigger("evt.a")
      make_trigger("evt.b")
      event = Event.new(%{action: "list_with_runs"}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert is_list(result.response)
      assert length(result.response) == 2
    end

    test "create with valid attrs returns {:ok, trigger}" do
      event = Event.new(%{action: "create", attrs: %{event_name: "new.event"}}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:ok, trigger} = result.response
      assert trigger.event_name == "engine:new.event"
    end

    test "create with invalid attrs returns changeset error" do
      event = Event.new(%{action: "create", attrs: %{event_name: ""}}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:error, %Ecto.Changeset{}} = result.response
    end

    test "create missing attrs key returns invalid_request" do
      event = Event.new(%{action: "create"}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:error, {:invalid_request, _}} = result.response
    end

    test "update with valid attrs returns {:ok, updated}" do
      t = make_trigger("evt.upd")
      event = Event.new(%{action: "update", trigger: t, attrs: %{enabled: false}}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:ok, updated} = result.response
      assert updated.enabled == false
    end

    test "update missing attrs key returns invalid_request" do
      t = make_trigger()
      event = Event.new(%{action: "update", trigger: t}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:error, {:invalid_request, _}} = result.response
    end

    test "delete removes trigger" do
      t = make_trigger("evt.del")
      event = Event.new(%{action: "delete", trigger: t}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:ok, _} = result.response
      assert Workflows.list_triggers() |> Enum.all?(&(&1.id != t.id))
    end

    test "assign_workflow links workflow to trigger" do
      t = make_trigger()
      w = make_workflow("W", "active")
      event = Event.new(%{action: "assign_workflow", trigger: t, workflow: w}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:ok, _} = result.response
      linked = Workflows.list_trigger_workflows(t.event_name)

      assert Enum.any?(linked, fn {trigger, workflow} ->
               trigger.id == t.id and workflow.id == w.id
             end)
    end

    test "remove_workflow unlinks workflow from trigger" do
      t = make_trigger()
      w = make_workflow()
      Workflows.assign_workflow_to_trigger(t, w)
      event = Event.new(%{action: "remove_workflow", trigger: t, workflow: w}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:ok, _} = result.response
    end

    test "list_workflows returns all workflows" do
      make_workflow("WA")
      make_workflow("WB")
      event = Event.new(%{action: "list_workflows"}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert is_list(result.response)
      assert length(result.response) >= 2
    end

    test "unknown action string returns invalid_request" do
      event = Event.new(%{action: "unknown_action"}, :engine)
      result = Api.handle_event(event, :trigger, nil)
      assert {:error, {:invalid_request, _}} = result.response
    end
  end

  defp insert_agent! do
    credential = SystemConfigFixtures.ai_credential_fixture()

    %ConfiguredAgent{}
    |> ConfiguredAgent.changeset(%{
      name: "API Routing Agent #{System.unique_integer([:positive, :monotonic])}",
      description: "",
      job: "Route incoming messages",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      strategy: "react",
      enabled_tool_keys: [],
      conversation_enabled: true,
      active: true,
      advanced_options: %{}
    })
    |> Repo.insert!()
  end
end
