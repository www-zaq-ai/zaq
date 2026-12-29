defmodule Zaq.Engine.RoutingRuleSettingsTest do
  use Zaq.DataCase, async: false

  import Zaq.AccountsFixtures

  alias Zaq.Accounts.{People, Person}
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Contracts.Record
  alias Zaq.Engine.{Api, ChannelConfig, IncomingMessageRouting, RoutingRuleSettings}
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Engine.Workflows.Workflow
  alias Zaq.Event
  alias Zaq.Permissions
  alias Zaq.SystemConfigFixtures

  defmodule ExpiredRoutingConfig do
    def get(:zaq, :incoming_routing_condition_timeout_ms, _default), do: 0
  end

  defmodule EditingAgentLookup do
    def get_conversation_enabled_agent(id) do
      Process.delete(__MODULE__).()
      Zaq.Agent.get_conversation_enabled_agent(id)
    end
  end

  setup do
    user =
      user_fixture(%{role: role_fixture(%{name: "super_admin"}), must_change_password: false})

    %{actor: %{provider: "bo", user_id: user.id}}
  end

  test "saves ordered rules, swaps positions without changing IDs, and rejects stale writes", %{
    actor: actor
  } do
    {:ok, legacy} = IncomingMessageRouting.upsert_rule(%{}, %{routing_mode: :none})
    original_revision = revision(%{})

    assert {:ok, saved} =
             replace(actor, %{}, original_revision, [
               builder("is_dm"),
               builder("has_attachments"),
               keep(legacy.id)
             ])

    assert [first, second, ^legacy] = saved.rules
    assert [1, 2, nil] == Enum.map(saved.rules, & &1.position)
    assert Enum.all?([first, second], &Repo.get!(Workflow, &1.condition_workflow_id).locked)

    assert {:ok, reordered} =
             replace(actor, %{}, saved.revision, [
               keep(second.id),
               keep(first.id),
               keep(legacy.id)
             ])

    assert Enum.map(reordered.rules, & &1.id) == [second.id, first.id, legacy.id]
    assert {:error, :stale_routing_rules} = replace(actor, %{}, original_revision, [])

    assert {:ok, %{count: 0}} = replace(actor, %{}, reordered.revision, [])
    assert IncomingMessageRouting.list_rules(%{}) == []
    refute Repo.get(Workflow, first.condition_workflow_id)
    refute Repo.get(Workflow, second.condition_workflow_id)
  end

  test "rejects cross-scope IDs, unauthorized callers and invalid condition ordering", %{
    actor: actor
  } do
    person = Repo.insert!(%Person{full_name: "Another scope"})
    scope = %{person_id: person.id}
    {:ok, rule} = IncomingMessageRouting.upsert_rule(scope, %{routing_mode: :none})

    assert {:error, :routing_rule_outside_scope} =
             replace(actor, %{}, revision(%{}), [keep(rule.id)])

    assert {:error, :unauthorized} = replace(nil, scope, revision(scope), [])

    assert {:error, :unauthorized} =
             replace(actor, scope, revision(scope), [], confidential: false)

    assert {:error, :invalid_routing_order} =
             replace(actor, scope, revision(scope), [always(), builder("is_dm")])

    assert {:error, :invalid_routing_scope} =
             replace(actor, %{person_id: "bad"}, revision(%{}), [])

    assert IncomingMessageRouting.list_rules(scope) == [rule]
  end

  test "Person channel rules require a saved receiving link and a target on that connector", %{
    actor: actor
  } do
    person = Repo.insert!(%Person{full_name: "Mailbox owner"})
    other = Repo.insert!(%Person{full_name: "Other owner"})

    imap =
      insert_connector("email:imap", %{"imap" => %{"selected_mailboxes" => ["INBOX"]}})

    smtp = insert_connector("email:smtp")

    {:ok, link} =
      People.add_channel(%{
        person_id: person.id,
        platform: "email",
        channel_config_id: imap.id,
        channel_identifier: "routing-owner@example.test"
      })

    {:ok, _sending_link} =
      People.add_channel(%{
        person_id: person.id,
        platform: "email",
        channel_config_id: smtp.id,
        channel_identifier: "routing-sender@example.test"
      })

    other_connector = insert_connector("mattermost")

    foreign_room =
      Repo.insert!(%RetrievalChannel{
        channel_config_id: other_connector.id,
        channel_id: "room",
        channel_name: "Other room",
        team_id: "test",
        team_name: "Test"
      })

    connector_scope = %{person_id: person.id, channel_config_id: imap.id}
    inbox_scope = Map.put(connector_scope, :topic_id, "INBOX")

    assert {:ok, %{rules: [rule]}} =
             replace(actor, inbox_scope, revision(inbox_scope), [builder("has_attachments")])

    for scope <- [
          %{inbox_scope | person_id: other.id},
          %{inbox_scope | topic_id: "Unselected"},
          %{connector_scope | channel_config_id: smtp.id},
          Map.put(connector_scope, :retrieval_channel_id, foreign_room.id)
        ] do
      assert {:error, :invalid_routing_scope} = replace(actor, scope, revision(scope), [always()])
      assert {:error, :invalid_routing_scope} = replace(actor, scope, revision(scope), [])
      assert {:error, :invalid_routing_scope} = read(actor, %{operation: :scope, scope: scope})
      assert {:error, :invalid_routing_scope} = preview(actor, %{scope: scope, facts: %{}})
      assert IncomingMessageRouting.list_rules(scope) == []
    end

    loaded_revision = revision(inbox_scope)
    assert {:ok, _} = People.delete_channel(link)
    assert {:error, :invalid_routing_scope} = replace(actor, inbox_scope, loaded_revision, [])
    assert IncomingMessageRouting.list_rules(inbox_scope) == [rule]
    assert Repo.get!(Workflow, rule.condition_workflow_id).locked
  end

  test "ordinary scopes require receiving capability and selected mailboxes", %{actor: actor} do
    smtp = insert_connector("email:smtp")
    imap = insert_connector("email:imap", %{"imap" => %{"selected_mailboxes" => ["INBOX"]}})
    inbox = %{channel_config_id: imap.id, topic_id: "INBOX"}

    for invalid <- [
          %{channel_config_id: smtp.id},
          %{inbox | topic_id: "Not selected"},
          Map.put(inbox, :retrieval_channel_id, 1)
        ] do
      assert {:error, :invalid_routing_scope} =
               replace(actor, invalid, revision(invalid), [always()])

      assert {:error, :invalid_routing_scope} = read(actor, %{operation: :scope, scope: invalid})
      assert {:error, :invalid_routing_scope} = preview(actor, %{scope: invalid, facts: %{}})
    end

    assert {:ok, %{count: 1}} = replace(actor, inbox, revision(inbox), [always()])
  end

  test "rolls back earlier writes and managed definitions if a later rule is invalid", %{
    actor: actor
  } do
    {:ok, legacy} = IncomingMessageRouting.upsert_rule(%{}, %{routing_mode: :none})

    assert {:error, {:unknown_routing_fact, "secret"}} =
             replace(actor, %{}, revision(%{}), [builder("is_dm"), builder("secret")])

    assert IncomingMessageRouting.list_rules(%{}) == [legacy]
    refute Repo.get_by(Workflow, managed_by: :incoming_routing)
  end

  test "portal initialization leaves a custom list without a fallback alone", %{actor: actor} do
    assert {:ok, %{rules: [rule]}} = replace(actor, %{}, revision(%{}), [builder("is_dm")])

    credential = SystemConfigFixtures.ai_credential_fixture()

    agent =
      Repo.insert!(%ConfiguredAgent{
        name: "Portal bootstrap agent",
        job: "Answer",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        conversation_enabled: true,
        active: true
      })

    event =
      Event.new(%{operation: :insert_if_absent, configured_agent_id: agent.id}, :engine,
        actor: %{kind: :system, subject: "user-portal-provisioner"},
        opts: [confidential: true]
      )

    assert {:ok, %{results: [%{status: "noop"}]}} =
             RoutingRuleSettings.write(event)

    assert IncomingMessageRouting.list_rules(%{}) == [rule]
    assert IncomingMessageRouting.get_rule(%{}) == nil
  end

  test "legacy clear and upsert commands cannot overwrite an authored fallback", %{actor: actor} do
    assert {:ok, %{rules: [condition, fallback]}} =
             replace(actor, %{}, revision(%{}), [builder("is_dm"), always()])

    for mode <- [:clear, :none] do
      event =
        Event.new(%{operation: :upsert_fallback, rules: [%{routing_mode: mode}]}, :engine,
          actor: actor,
          opts: [confidential: true]
        )

      assert {:error, ":authored_routing_fallback"} = RoutingRuleSettings.write(event)
    end

    assert IncomingMessageRouting.list_rules(%{}) == [condition, fallback]
  end

  test "moves the previous fallback before putting a different rule in its slot", %{actor: actor} do
    assert {:ok, %{rules: [first, fallback], revision: revision}} =
             replace(actor, %{}, revision(%{}), [builder("is_dm"), always()])

    replaced_fallback = Map.merge(always(), %{id: first.id})
    new_condition = Map.put(builder("has_attachments"), "id", fallback.id)

    assert {:ok, %{rules: [condition, unconditional]}} =
             replace(actor, %{}, revision, [new_condition, replaced_fallback])

    assert condition.id == fallback.id
    assert unconditional.id == first.id
    refute Repo.get(Workflow, first.condition_workflow_id)
  end

  test "person merges keep ordered conditions and person deletion releases them", %{actor: actor} do
    survivor = Repo.insert!(%Person{full_name: "Survivor"})
    other = Repo.insert!(%Person{full_name: "Other"})
    survivor_scope = %{person_id: survivor.id}
    other_scope = %{person_id: other.id}

    assert {:ok, %{rules: [first]}} =
             replace(actor, survivor_scope, revision(survivor_scope), [builder("is_dm")])

    assert {:ok, %{rules: [second]}} =
             replace(actor, other_scope, revision(other_scope), [builder("has_attachments")])

    assert {:ok, _} = People.merge_persons(survivor, [other])
    assert [merged_first, merged_second] = IncomingMessageRouting.list_rules(survivor_scope)
    assert {merged_first.id, merged_first.position} == {first.id, 1}
    assert {merged_second.id, merged_second.position} == {second.id, 2}
    assert Repo.get!(Workflow, second.condition_workflow_id).locked

    assert {:ok, _} = People.delete_person(Repo.reload!(survivor))
    assert IncomingMessageRouting.list_rules(survivor_scope) == []
    refute Repo.get(Workflow, first.condition_workflow_id)
    refute Repo.get(Workflow, second.condition_workflow_id)
  end

  test "person merge rejects competing explicitly authored fallbacks", %{actor: actor} do
    survivor = Repo.insert!(%Person{full_name: "Survivor"})
    other = Repo.insert!(%Person{full_name: "Other"})
    survivor_scope = %{person_id: survivor.id}
    other_scope = %{person_id: other.id}

    assert {:ok, _} = replace(actor, survivor_scope, revision(survivor_scope), [always()])
    assert {:ok, _} = replace(actor, other_scope, revision(other_scope), [always()])
    assert {:error, :conflicting_routing_fallbacks} = People.merge_persons(survivor, [other])
    assert [_] = IncomingMessageRouting.list_rules(survivor_scope)
    assert [_] = IncomingMessageRouting.list_rules(other_scope)
  end

  for {other_count, result} <- [{49, :fits}, {50, :overflows}] do
    test "person merge #{result} with #{50 + other_count} conditions and one retained fallback",
         %{actor: actor} do
      survivor = Repo.insert!(%Person{full_name: "Survivor"})
      other = Repo.insert!(%Person{full_name: "Other"})
      connector = insert_connector("mattermost")

      for person <- [survivor, other] do
        assert {:ok, _} =
                 People.add_channel(%{
                   "person_id" => person.id,
                   "platform" => "mattermost",
                   "channel_identifier" => "scope-#{person.id}",
                   "channel_config_id" => connector.id
                 })
      end

      survivor_scope = %{person_id: survivor.id, channel_config_id: connector.id}
      other_scope = %{person_id: other.id, channel_config_id: connector.id}
      separate_scope = %{person_id: other.id}
      workflow = condition_workflow("Shared merge condition")
      condition = link(workflow)

      assert {:ok, _} =
               replace(
                 actor,
                 survivor_scope,
                 revision(survivor_scope),
                 List.duplicate(condition, 50) ++ [always()]
               )

      assert {:ok, _} =
               replace(
                 actor,
                 other_scope,
                 revision(other_scope),
                 List.duplicate(condition, unquote(other_count))
               )

      assert {:ok, _} = replace(actor, separate_scope, revision(separate_scope), [condition])

      before =
        Enum.map(
          [survivor_scope, other_scope, separate_scope],
          &IncomingMessageRouting.list_rules/1
        )

      merged = People.merge_persons(survivor, [other])

      case unquote(result) do
        :fits ->
          assert {:ok, _} = merged

          assert [%{count: 100}, %{count: 1}] =
                   IncomingMessageRouting.count_rules([survivor_scope, %{person_id: survivor.id}])

        :overflows ->
          assert {:error, {:routing_rule_limit_exceeded, scope}} = merged
          assert Map.take(scope, Map.keys(survivor_scope)) == survivor_scope
          assert Repo.get!(Person, survivor.id).full_name == "Survivor"
          assert Repo.get!(Person, other.id).full_name == "Other"

          assert Enum.map(
                   [survivor_scope, other_scope, separate_scope],
                   &IncomingMessageRouting.list_rules/1
                 ) == before
      end
    end
  end

  test "fallback writes can fill the last slot, replace or clear, but cannot exceed capacity",
       %{actor: actor} do
    workflow = condition_workflow("Shared capacity condition")
    condition = link(workflow)
    rules = List.duplicate(condition, 99)
    assert {:ok, _} = replace(actor, %{}, revision(%{}), rules)

    put_fallback = fn mode ->
      Event.new(%{operation: :upsert_fallback, rules: [%{routing_mode: mode}]}, :engine,
        actor: actor,
        opts: [confidential: true]
      )
      |> Api.handle_event(:upsert_incoming_message_routing_rules, %{})
      |> Map.fetch!(:response)
    end

    assert {:ok, %{results: [%{status: "upserted"}]}} = put_fallback.(:none)
    assert [%{count: 100}] = IncomingMessageRouting.count_rules([%{}])
    assert {:ok, %{results: [%{status: "upserted"}]}} = put_fallback.(:none)
    assert {:ok, %{results: [%{status: "deleted"}]}} = put_fallback.(:clear)

    assert {:ok, _} = replace(actor, %{}, revision(%{}), rules ++ [condition])
    assert {:error, error} = put_fallback.(:none)
    assert error =~ "routing_rule_limit_exceeded"
    assert [%{count: 100}] = IncomingMessageRouting.count_rules([%{}])
    assert IncomingMessageRouting.get_rule(%{}) == nil
  end

  test "a conditional rule can match ambient chat before the compatibility fallback", %{
    actor: actor
  } do
    assert {:ok, %{rules: [rule]}} =
             replace(actor, %{}, revision(%{}), [builder("has_attachments")])

    incoming =
      Incoming.new(%{
        content: "message",
        provider: :mattermost,
        channel_id: "room",
        attachments: [%Zaq.Contracts.Record{id: "attachment", kind: :file}],
        routing_context: %{chat_evidence: %{is_dm: false}}
      })

    opts = [chat_eligibility: true]
    assert %{mode: :none, rule: ^rule} = IncomingMessageRouting.resolve(incoming, opts)

    assert %{mode: :silent, rule: nil} =
             IncomingMessageRouting.resolve(%{incoming | attachments: []}, opts)

    assert {:error, :timeout} =
             IncomingMessageRouting.resolve(
               incoming,
               Keyword.put(opts, :config, ExpiredRoutingConfig)
             )

    assert %{mode: :none, rule: nil, source: :no_matching_rule} =
             IncomingMessageRouting.resolve(%{incoming | attachments: []})
  end

  test "routing uses the selected managed condition when its rule is removed during agent lookup",
       %{actor: actor} do
    assert_rule_survives_concurrent_edit(actor, builder("is_dm"), fn rule ->
      refute Repo.get(Workflow, rule.condition_workflow_id)
    end)
  end

  test "routing uses captured composed dependencies when the last reference is removed",
       %{actor: actor} do
    child = condition_workflow("Routing dependency")
    root = composed_workflow("Routing root", child)

    assert_rule_survives_concurrent_edit(actor, link(root), fn _rule ->
      assert {:ok, _} = Workflows.delete_workflow(root)
      assert {:ok, _} = Workflows.delete_workflow(child)
    end)
  end

  test "counts only local rules and reads exact-scope drafts without returning workflow internals",
       %{actor: actor} do
    person = Repo.insert!(%Person{full_name: "Scope"})
    scope = %{person_id: person.id}
    assert {:ok, _} = replace(actor, %{}, revision(%{}), [always()])
    assert {:ok, saved} = replace(actor, scope, revision(scope), [builder("is_dm"), always()])

    assert {:ok, [%{scope: %{}, count: 1}, %{scope: ^scope, count: 2}, %{count: 0}]} =
             read(actor, %{
               operation: :counts,
               scopes: [%{}, scope, %{person_id: person.id + 100_000}]
             })

    assert {:ok, detail} = read(actor, %{operation: :scope, scope: scope})
    assert detail.revision == saved.revision

    assert [
             %{condition: %{mode: :builder, params: %{"conditions" => [%{"key" => "is_dm"}]}}},
             %{condition: %{mode: :always}}
           ] = detail.rules

    refute Enum.any?(detail.workflows.entries, &(&1.id == hd(saved.rules).condition_workflow_id))
    assert {:error, :unauthorized} = read(nil, %{operation: :scope, scope: scope})
  end

  test "preview uses draft conditions and inherited routing without saving anything", %{
    actor: actor
  } do
    person = Repo.insert!(%Person{full_name: "Scope"})
    scope = %{person_id: person.id}
    assert {:ok, %{rules: [fallback]}} = replace(actor, %{}, revision(%{}), [always()])

    input = %{scope: scope, rules: [builder("is_dm")], chat: true}

    assert {:ok,
            %{decision: %{mode: :none, rule_id: {:draft, 1}}, checked: [%{outcome: :matched}]}} =
             preview(actor, Map.put(input, :facts, %{"is_dm" => true}))

    assert {:ok, %{decision: %{mode: :none, rule_id: id}, checked: checked}} =
             preview(actor, Map.put(input, :facts, %{"is_dm" => false}))

    assert id == fallback.id
    assert Enum.map(checked, & &1.outcome) == [:non_match, :matched]
    assert IncomingMessageRouting.list_rules(scope) == []
    refute Repo.get_by(Workflow, managed_by: :incoming_routing)
    assert {:error, :unauthorized} = preview(nil, Map.put(input, :facts, %{}))
  end

  test "preview refuses a stale draft with keep and still accepts a persisted-only preview", %{
    actor: actor
  } do
    scope = %{}
    assert {:ok, initial} = replace(actor, scope, revision(scope), [builder("is_dm"), always()])
    [first, _] = initial.rules

    assert {:ok, _} =
             replace(actor, scope, initial.revision, [
               Map.put(builder("has_attachments"), "id", first.id),
               always()
             ])

    input = %{
      scope: scope,
      revision: initial.revision,
      rules: [keep(first.id), always()],
      facts: %{"is_dm" => true}
    }

    assert {:error, :stale_routing_rules} = preview(actor, input)

    assert {:error, :invalid_routing_request} =
             preview(actor, %{input | revision: nil})

    assert {:error, :stale_routing_rules} = replace(actor, scope, initial.revision, input.rules)

    assert {:ok, %{checked: [%{outcome: :non_match}, %{outcome: :matched}]}} =
             preview(actor, Map.drop(input, [:revision, :rules]))
  end

  test "picker, preview and save agree on ownership of locks on roots and dependencies", %{
    actor: actor
  } do
    external = condition_workflow("External")
    shared = condition_workflow("Shared")
    assert {:ok, _} = Workflows.lock_workflow(external)
    root = composed_workflow("External dependency", external)
    allowed = composed_workflow("Shared dependency", shared)

    person = Repo.insert!(%Person{full_name: "Another rule owner"})
    scope = %{person_id: person.id}
    assert {:ok, _} = replace(actor, scope, revision(scope), [link(shared)])

    assert {:ok, detail} = read(actor, %{operation: :scope, scope: %{}})
    ids = Enum.map(detail.workflows.entries, & &1.id)
    assert shared.id in ids
    assert allowed.id in ids
    refute external.id in ids
    refute root.id in ids

    for rejected <- [external, root] do
      assert {:ok, %{decision: %{mode: :error}}} =
               preview(actor, %{scope: %{}, rules: [link(rejected)], facts: %{"is_dm" => true}})

      assert {:error, :condition_workflow_lock_unowned} =
               replace(actor, %{}, revision(%{}), [link(rejected)])
    end

    assert {:ok, %{decision: %{mode: :none, rule_id: {:draft, 1}}}} =
             preview(actor, %{scope: %{}, rules: [link(allowed)], facts: %{"is_dm" => true}})

    assert {:ok, %{count: 1}} = replace(actor, %{}, revision(%{}), [link(allowed)])
  end

  test "a guarded workflow is unavailable in the picker, preview and save", %{actor: actor} do
    workflow = condition_workflow("Guarded condition")
    [node] = workflow.nodes

    workflow =
      workflow
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_embed(:edges, [
        %Zaq.Engine.Workflows.Step.Edge{
          from: "start",
          to: node.name,
          condition: %{"field" => "is_dm", "op" => "eq", "value" => true}
        }
      ])
      |> Repo.update!()

    assert {:ok, detail} = read(actor, %{operation: :scope, scope: %{}})
    refute Enum.any?(detail.workflows.entries, &(&1.id == workflow.id))

    assert {:ok, %{decision: %{mode: :error}}} =
             preview(actor, %{scope: %{}, rules: [link(workflow)], facts: %{"is_dm" => false}})

    assert {:error, :condition_workflow_conditional_edge} =
             replace(actor, %{}, revision(%{}), [link(workflow)])

    assert IncomingMessageRouting.list_rules(%{}) == []
    refute Repo.reload!(workflow).locked
  end

  test "preview validates a later invalid builder even when the first rule matches", %{
    actor: actor
  } do
    first = condition_workflow("First match")

    invalid =
      %{
        routing_mode: :none,
        condition: %{
          mode: :builder,
          params: %{
            "conditions" => [%{"key" => "not_a_routing_fact", "value" => true}]
          }
        }
      }

    workflow_count = Repo.aggregate(Workflow, :count)
    rules = [link(first), invalid]

    assert {:ok, %{decision: %{mode: :error}, checked: []}} =
             preview(actor, %{scope: %{}, rules: rules, facts: %{"is_dm" => true}})

    assert {:error, {:unknown_routing_fact, "not_a_routing_fact"}} =
             replace(actor, %{}, revision(%{}), rules)

    assert IncomingMessageRouting.list_rules(%{}) == []
    assert Repo.aggregate(Workflow, :count) == workflow_count
    refute Repo.reload!(first).locked
  end

  test "workflow listing batches dependency and permission queries and checks transitive grants" do
    person = Repo.insert!(%Person{full_name: "Workflow administrator"})
    user = admin_fixture(%{must_change_password: false})
    actor = %{provider: "bo", user_id: user.id, person_id: person.id}
    shared = condition_workflow("Allowed child")
    hidden = condition_workflow("Hidden child")
    root = composed_workflow("Allowed root", shared)
    denied = composed_workflow("Denied root", hidden)

    for workflow <- [shared, root, denied] do
      assert {:ok, _} =
               Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})
    end

    {initial, baseline_queries} = measure_picker_queries(actor)

    extra =
      for i <- 1..10 do
        workflow = composed_workflow("Extra #{i}", shared)

        assert {:ok, _} =
                 Permissions.grant(workflow, %{person_id: person.id, access_rights: ["run"]})

        workflow.id
      end

    {expanded, expanded_queries} = measure_picker_queries(actor)
    assert MapSet.new(initial) == MapSet.new([shared.id, root.id])
    assert MapSet.new(expanded) == MapSet.new(initial ++ extra)
    assert expanded_queries <= baseline_queries + 1
  end

  test "pagination preserves eligible choices when the first raw page is filtered", %{
    actor: actor
  } do
    Repo.insert_all(
      Workflow,
      for i <- 1..50 do
        %{
          id: Ecto.UUID.generate(),
          name: "Filtered #{i}",
          status: "active",
          inserted_at: ~U[2026-01-01 00:00:00Z],
          updated_at: ~U[2026-01-01 00:00:00Z]
        }
      end
    )

    eligible = condition_workflow("Valid next page")
    assert {:ok, first} = read(actor, %{operation: :scope, scope: %{}})
    assert first.workflows == %{entries: [], next_offset: 50}

    assert {:ok, second} = read(actor, %{operation: :scope, scope: %{}, workflow_offset: 50})

    assert second.workflows == %{
             entries: [%{id: eligible.id, name: eligible.name}],
             next_offset: nil
           }
  end

  test "text and audio conditions choose the same ordered rule in preview and runtime", %{
    actor: actor
  } do
    condition = %{
      mode: :builder,
      params: %{
        "match" => "all",
        "conditions" => [
          %{"key" => "has_text", "value" => false},
          %{"key" => "attachment_media_categories", "op" => "contains", "value" => "audio"}
        ]
      }
    }

    assert {:ok, %{rules: [audio_rule, fallback]}} =
             replace(actor, %{}, revision(%{}), [
               %{routing_mode: :none, condition: condition},
               always()
             ])

    audio = %Record{id: "voice", kind: :file, mime_type: "audio/ogg"}
    image = %Record{id: "photo", kind: :file, mime_type: "image/png"}

    for {provider, content, attachments, expected} <- [
          {:telegram, nil, [audio], audio_rule},
          {:mattermost, " \n", [image, audio], audio_rule},
          {:web, "", [audio], audio_rule},
          {:email, "", [image], fallback},
          {:telegram, "Caption", [audio], fallback},
          {:web, "Text only", [], fallback}
        ] do
      incoming =
        Incoming.new(%{
          provider: provider,
          content: content,
          channel_id: "room",
          attachments: attachments
        })

      facts = Incoming.routing_facts(incoming)
      assert IncomingMessageRouting.resolve(incoming).rule.id == expected.id

      assert {:ok, %{decision: %{rule_id: rule_id}}} =
               preview(actor, %{scope: %{}, facts: facts})

      assert rule_id == expected.id
    end

    assert {:ok, %{decision: %{rule_id: fallback_id}}} =
             preview(actor, %{scope: %{}, facts: %{"attachment_media_categories" => ["audio"]}})

    assert fallback_id == fallback.id
  end

  defp preview(actor, input) do
    input =
      if is_list(input[:rules]),
        do: Map.put_new_lazy(input, :revision, fn -> revision(input.scope) end),
        else: input

    input
    |> Event.new(:engine, actor: actor, opts: [confidential: true])
    |> Api.handle_event(:preview_incoming_message_routing, %{})
    |> Map.fetch!(:response)
  end

  defp read(actor, request) do
    request
    |> Event.new(:engine, actor: actor, opts: [confidential: true])
    |> Api.handle_event(:get_incoming_message_routing_rules, %{})
    |> Map.fetch!(:response)
  end

  defp replace(actor, scope, revision, rules, opts \\ [confidential: true]) do
    %{operation: :replace_scope, scope: scope, revision: revision, rules: rules}
    |> Event.new(:engine, actor: actor, opts: opts)
    |> Api.handle_event(:upsert_incoming_message_routing_rules, %{})
    |> Map.fetch!(:response)
  end

  defp revision(scope),
    do: RoutingRuleSettings.revision(scope, IncomingMessageRouting.list_rules(scope))

  defp assert_rule_survives_concurrent_edit(actor, condition, after_delete) do
    credential = SystemConfigFixtures.ai_credential_fixture()

    agent =
      Repo.insert!(%ConfiguredAgent{
        name: "Routing snapshot agent",
        job: "Answer",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        conversation_enabled: true,
        active: true
      })

    condition =
      condition
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.merge(%{"routing_mode" => "agent", "configured_agent_id" => agent.id})

    assert {:ok, %{rules: [rule, _fallback], revision: revision}} =
             replace(actor, %{}, revision(%{}), [condition, always()])

    incoming =
      Incoming.new(%{
        content: "direct message",
        provider: :mattermost,
        channel_id: "room",
        routing_context: %{chat_evidence: %{is_dm: true}}
      })

    opts = [config: Zaq.TestSupport.RoutingTimeoutConfig]

    {decision, queries} =
      Zaq.QueryRecorder.capture(fn -> IncomingMessageRouting.resolve(incoming, opts) end)

    assert %{mode: :agent, rule: ^rule} = decision
    assert [_read] = Enum.filter(queries, &String.contains?(&1.query, ~s("workflows")))

    Process.put(EditingAgentLookup, fn ->
      assert {:ok, %{count: 1}} = replace(actor, %{}, revision, [always()])
      after_delete.(rule)
    end)

    opts = Keyword.put(opts, :agent_module, EditingAgentLookup)
    assert %{mode: :agent, rule: ^rule} = IncomingMessageRouting.resolve(incoming, opts)
    assert %{mode: :none, rule: %{position: nil}} = IncomingMessageRouting.resolve(incoming, opts)
  end

  defp insert_connector(provider, settings \\ %{}) do
    Repo.insert!(%ChannelConfig{
      name: provider,
      provider: provider,
      kind: "retrieval",
      enabled: false,
      url: "https://example.test",
      token: "",
      settings: settings
    })
  end

  defp keep(id), do: %{id: id, routing_mode: "none", condition: "keep"}
  defp always, do: %{routing_mode: "none", condition: "always"}

  defp link(workflow) do
    %{routing_mode: :none, condition: %{mode: :workflow, workflow_id: workflow.id}}
  end

  defp condition_workflow(name) do
    Repo.insert!(%Workflow{
      name: name,
      status: "active",
      nodes: [
        %Node{
          name: "eligible",
          type: "action",
          module: "Zaq.Agent.Tools.Workflow.Condition",
          index: 0,
          params: %{
            "on_fail" => "continue",
            "conditions" => [%{"key" => "is_dm", "value" => true}]
          }
        }
      ]
    })
  end

  defp composed_workflow(name, dependency) do
    Repo.insert!(%Workflow{
      name: name,
      status: "active",
      nodes: [
        %Node{
          name: "nested",
          type: "workflow",
          index: 0,
          params: %{"workflow_ref" => dependency.id}
        }
      ]
    })
  end

  defp measure_picker_queries(actor) do
    ref = make_ref()
    caller = self()

    :ok =
      :telemetry.attach(
        ref,
        [:zaq, :repo, :query],
        fn _, _, _, {caller, ref} ->
          if self() == caller, do: send(caller, ref)
        end,
        {caller, ref}
      )

    try do
      assert {:ok, detail} = read(actor, %{operation: :scope, scope: %{}})
      {Enum.map(detail.workflows.entries, & &1.id), count_queries(ref, 0)}
    after
      :telemetry.detach(ref)
    end
  end

  defp count_queries(ref, count) do
    receive do
      ^ref -> count_queries(ref, count + 1)
    after
      0 -> count
    end
  end

  defp builder(key) do
    %{
      "routing_mode" => "none",
      "condition" => %{
        "mode" => "builder",
        "params" => %{"conditions" => [%{"key" => key, "value" => true}]}
      }
    }
  end
end
