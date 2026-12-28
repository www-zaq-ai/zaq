defmodule ZaqWeb.RoutingRulesBrowserTest do
  use Zaq.DataCase, async: false

  import Mox
  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  alias Zaq.Accounts
  alias Zaq.Accounts.{People, Person}
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Contracts.Record
  alias Zaq.Engine.{ChannelConfig, IncomingMessageRouting, RoutingRuleSettings}
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Engine.Workflows.{Workflow, WorkflowRun}
  alias Zaq.Event
  alias Zaq.TestSupport.HistoryBrowser

  @moduletag :real_browser
  @password "StrongPass1!"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    key = :incoming_routing_condition_timeout_ms
    original = Application.fetch_env(:zaq, key)
    Application.put_env(:zaq, key, 3_000)

    on_exit(fn ->
      case original do
        {:ok, timeout} -> Application.put_env(:zaq, key, timeout)
        :error -> Application.delete_env(:zaq, key)
      end
    end)

    :ok
  end

  @tag timeout: 240_000
  test "authors and previews exact-scope rules across Back Office settings" do
    stub(Zaq.NodeRouterMock, :find_node, fn _ -> node() end)
    Zaq.DataCase.isolate_event_registry()

    {:ok, admin} = Accounts.change_password(super_admin_fixture(), %{password: @password})
    {:ok, staff} = Accounts.change_password(staff_fixture(), %{password: @password})

    fixture = routing_fixture(admin)

    HistoryBrowser.run!(
      %{
        runner: "test/e2e/support/routing-rules-browser.cjs",
        admin: admin.username,
        staff: staff.username,
        agent: fixture.agent.name,
        workflow: fixture.workflow.name,
        imap_id: fixture.imap.id,
        mattermost_id: fixture.mattermost.id,
        retrieval_id: fixture.retrieval.id,
        widget_id: fixture.widget.id,
        person_id: fixture.person.id,
        person_channel_id: fixture.channel.id
      },
      fn stage, state ->
        assert_stage(stage, fixture)
        {%{}, state}
      end
    )
  end

  defp routing_fixture(admin) do
    mattermost = connector("mattermost", "Browser Mattermost", %{}, true)

    retrieval =
      Repo.insert!(%RetrievalChannel{
        channel_config_id: mattermost.id,
        channel_id: "browser-support",
        channel_name: "Browser support room",
        team_id: "browser",
        team_name: "Browser"
      })

    imap =
      connector("email:imap", "Browser IMAP", %{
        "imap" => %{
          "username" => "routing@example.test",
          "selected_mailboxes" => ["INBOX", "Support"]
        }
      })

    widget =
      connector("web_widget", "Browser widget", %{"allowed_domains" => ["https://example.test"]})

    person =
      Repo.insert!(%Person{full_name: "Browser routing person", email: "routing@example.test"})

    {:ok, channel} =
      People.add_channel(%{
        person_id: person.id,
        platform: "email",
        channel_identifier: person.email,
        channel_config_id: imap.id
      })

    workflow = condition_workflow("Browser saved condition", "continue")
    condition_workflow("Browser ineligible condition", "halt")

    %{
      admin: admin,
      mattermost: mattermost,
      retrieval: retrieval,
      imap: imap,
      widget: widget,
      person: person,
      channel: channel,
      workflow: workflow,
      agent: configured_agent(),
      seed: Repo.get_by!(Workflow, managed_by: :incoming_routing_default)
    }
  end

  defp connector(provider, name, settings, enabled \\ false) do
    Repo.insert!(%ChannelConfig{
      provider: provider,
      kind: "retrieval",
      name: name,
      url: "http://127.0.0.1:1",
      token: "",
      enabled: enabled,
      settings: settings
    })
  end

  defp configured_agent do
    credential = ai_credential_fixture()

    %ConfiguredAgent{}
    |> ConfiguredAgent.changeset(%{
      name: "Browser routing agent",
      job: "Answer messages that match the scope",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      strategy: "react",
      active: true,
      conversation_enabled: true
    })
    |> Repo.insert!()
  end

  defp condition_workflow(name, on_fail) do
    Repo.insert!(%Workflow{
      name: name,
      status: "active",
      nodes: [
        %Node{
          name: "Match attachments",
          index: 0,
          type: "action",
          module: "Zaq.Agent.Tools.Workflow.Condition",
          params: %{
            "on_fail" => on_fail,
            "conditions" => [%{"key" => "has_attachments", "value" => true}]
          }
        }
      ]
    })
  end

  defp assert_stage("global-saved", fixture) do
    assert [first, linked, duplicate] = IncomingMessageRouting.list_rules(%{})
    assert [1, 2, 3] == Enum.map([first, linked, duplicate], & &1.position)
    assert first.configured_agent_id == fixture.agent.id
    assert duplicate.configured_agent_id == fixture.agent.id
    assert linked.condition_workflow_id == fixture.workflow.id
    assert linked.routing_mode == :none
    assert Repo.get!(Workflow, fixture.workflow.id).locked
    refute duplicate.condition_workflow_id == first.condition_workflow_id

    conditions =
      Repo.get!(Workflow, first.condition_workflow_id).nodes |> hd() |> Map.fetch!(:params)

    assert %{"conditions" => [%{"match" => "any", "conditions" => [dm, mention]}]} = conditions
    assert %{"key" => "is_dm", "value" => false} = dm
    assert %{"key" => "explicit_bot_mention", "value" => true} = mention
    assert Repo.aggregate(WorkflowRun, :count) == 0

    agent_id = fixture.agent.id

    assert %{mode: :agent, configured_agent_id: ^agent_id} =
             resolve_chat(%{"is_dm" => false})

    assert %{mode: :silent} = resolve_chat(%{})

    attachment = %Record{id: "browser-attachment", kind: :file, mime_type: "image/png"}
    assert %{mode: :none, source: :global} = resolve_chat(%{}, [attachment])
  end

  defp assert_stage("concurrent-retrieval-edit", fixture) do
    scope = retrieval_scope(fixture)
    assert [linked] = IncomingMessageRouting.list_rules(scope)
    assert linked.condition_workflow_id == fixture.workflow.id
    assert IncomingMessageRouting.list_rules(%{channel_config_id: fixture.mattermost.id}) == []

    request = %{
      operation: :replace_scope,
      scope: scope,
      revision: RoutingRuleSettings.revision(scope, [linked]),
      rules: [
        %{id: linked.id, routing_mode: :none, condition: :keep},
        %{routing_mode: :none, condition: :always}
      ]
    }

    actor = %{provider: "bo", user_id: fixture.admin.id}

    assert {:ok, %{count: 2}} =
             request
             |> Event.new(:engine, actor: actor, opts: [confidential: true])
             |> RoutingRuleSettings.write()
  end

  defp assert_stage("retrieval-cleared", fixture) do
    assert IncomingMessageRouting.list_rules(retrieval_scope(fixture)) == []
    assert Repo.get!(Workflow, fixture.workflow.id).locked
  end

  defp assert_stage("other-scopes-saved", fixture) do
    imap_id = fixture.imap.id

    assert [%{routing_mode: :none}] =
             IncomingMessageRouting.list_rules(%{channel_config_id: imap_id, topic_id: "INBOX"})

    assert IncomingMessageRouting.list_rules(%{channel_config_id: imap_id, topic_id: "Support"}) ==
             []

    assert [%{routing_mode: :none}] =
             IncomingMessageRouting.list_rules(%{channel_config_id: fixture.widget.id})

    assert Repo.get!(ChannelConfig, fixture.widget.id).name == "Browser widget after routing"

    assert [%{routing_mode: :none}] =
             IncomingMessageRouting.list_rules(%{
               person_id: fixture.person.id,
               channel_config_id: imap_id,
               topic_id: "INBOX"
             })

    assert IncomingMessageRouting.list_rules(%{person_id: fixture.person.id}) == []
  end

  defp assert_stage("released", fixture) do
    refute Repo.get!(Workflow, fixture.workflow.id).locked
    assert Repo.get!(Workflow, fixture.seed.id).locked
    assert [first, duplicate] = IncomingMessageRouting.list_rules(%{})
    refute first.condition_workflow_id == duplicate.condition_workflow_id
    assert Repo.aggregate(WorkflowRun, :count) == 0
  end

  defp resolve_chat(facts, attachments \\ []) do
    Incoming.new(%{
      content: "Synthetic routing message",
      channel_id: "routing",
      provider: :mattermost,
      routing_context: %{chat_evidence: facts},
      attachments: attachments
    })
    |> IncomingMessageRouting.resolve(chat_eligibility: true)
  end

  defp retrieval_scope(fixture),
    do: %{channel_config_id: fixture.mattermost.id, retrieval_channel_id: fixture.retrieval.id}
end
