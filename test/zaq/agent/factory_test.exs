defmodule Zaq.Agent.FactoryTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.ActionScheduleFixtures, only: [scheduling_actor: 1]
  import Zaq.SystemConfigFixtures

  alias Jido.AI.Actions.Skill.LoadResource
  alias Jido.AI.Actions.Skill.LoadSkill
  alias Jido.AI.Context, as: AIContext
  alias Jido.AI.Skill.Resources
  alias Zaq.Accounts.Person
  alias Zaq.Agent
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.Factory
  alias Zaq.Agent.InputPrompt
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Skills
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Agent.Tools.SearchKnowledgeBase
  alias Zaq.Agent.Tools.Web.Browsing
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.ResolvedCredential
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Event
  alias Zaq.TestSupport.{IntegrationAgent, OpenAIStub, ToolCallingLLMStub}

  @execution_actor %{kind: :system, subject: "factory-test"}

  defmodule RuntimeCredentialRouter do
    def dispatch(%Event{} = event) do
      routed = %{event | response: Process.get(:runtime_credential_response)}
      send(self(), {:runtime_credential_event, event, routed})
      routed
    end
  end

  test "lifecycle config requires an actor while structural inspection remains supported" do
    config = %ConfiguredAgent{job: "Lifecycle", enabled_tool_keys: [], credential: nil}
    assert {:error, :missing_execution_actor} = Factory.runtime_config(config, [])
    assert {:error, :invalid_execution_actor} = Factory.runtime_config(config, actor: %{})
    assert {:ok, structural} = Factory.runtime_config(config)
    assert {:ok, runtime} = Factory.runtime_config(config, actor: @execution_actor)
    assert runtime.execution_actor == @execution_actor
    assert runtime.tool_context.actor == @execution_actor

    assert Map.delete(runtime, :execution_actor) ==
             Map.update!(structural, :tool_context, &Map.put(&1, :actor, @execution_actor))
  end

  test "lifecycle config resolves the effective Person grant once and records only dependency identity" do
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Factory Person"}))

    credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://person.example.com/v1",
        api_key: "legacy-key"
      })

    connect_credential = Connect.get_credential!(credential.connect_credential_id)

    assert {:ok, connect_credential} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :optional
             })

    assert {:ok, personal_grant} =
             Connect.replace_credential_grant(
               connect_credential,
               {:person, person.id},
               %{api_key: "person-key"}
             )

    agent = %ConfiguredAgent{
      job: "Lifecycle",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      credential_id: credential.id,
      credential: credential,
      advanced_options: %{}
    }

    actor = %{person: %{id: person.id}}
    assert {:ok, runtime} = Factory.runtime_config(agent, actor: actor)
    assert runtime.llm_opts[:api_key] == "person-key"

    assert runtime.credential_dependency == %{
             credential_id: connect_credential.id,
             effective_person_id: person.id,
             grant_id: personal_grant.grant_id,
             owner_type: "person",
             expires_at: nil
           }

    refute inspect(runtime.credential_dependency) =~ "person-key"
  end

  test "lifecycle config propagates Connect selection errors without a global fallback" do
    person = Repo.insert!(Person.changeset(%Person{}, %{full_name: "Required Person"}))
    credential = ai_credential_fixture(%{api_key: "legacy-key"})
    connect_credential = Connect.get_credential!(credential.connect_credential_id)

    assert {:ok, _} =
             Connect.update_credential(connect_credential, %{
               personal_credential_policy: :required
             })

    agent = %ConfiguredAgent{
      job: "Lifecycle",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      credential_id: credential.id,
      credential: credential,
      advanced_options: %{}
    }

    assert {:error, %{credential_id: credential_id, reason: :personal_credential_required}} =
             Factory.runtime_config(agent, actor: %{person: %{id: person.id}})

    assert credential_id == connect_credential.id
  end

  test "lifecycle config loads an unloaded AI credential association before resolving" do
    credential = ai_credential_fixture(%{api_key: "canonical-key"})

    agent = %ConfiguredAgent{
      job: "Lifecycle",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      credential_id: credential.id,
      advanced_options: %{}
    }

    assert %Ecto.Association.NotLoaded{} = agent.credential
    assert {:ok, runtime} = Factory.runtime_config(agent, actor: @execution_actor)
    assert runtime.llm_opts[:api_key] == "canonical-key"
    assert runtime.credential_dependency.credential_id == credential.connect_credential_id
  end

  test "lifecycle config resolves credentials through a confidential Engine event" do
    credential = ai_credential_fixture(%{api_key: "stored-secret"})

    resolved = %ResolvedCredential{
      credential_id: credential.connect_credential_id,
      grant_id: 44,
      owner_type: "system",
      owner_id: nil,
      auth_kind: "api_key",
      request_format: "bearer",
      authentication: %{api_key: "routed-secret"}
    }

    Process.put(
      :runtime_credential_response,
      {:ok,
       %{
         credential: %{
           id: credential.id,
           provider: credential.provider,
           endpoint: credential.endpoint,
           metadata: credential.metadata,
           sovereign: credential.sovereign,
           connect_credential_id: credential.connect_credential_id
         },
         resolved_credential: resolved
       }}
    )

    on_exit(fn -> Process.delete(:runtime_credential_response) end)

    agent = %ConfiguredAgent{
      job: "Lifecycle",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      credential_id: credential.id,
      advanced_options: %{}
    }

    assert {:ok, runtime} =
             Factory.runtime_config(agent,
               actor: @execution_actor,
               node_router_module: RuntimeCredentialRouter
             )

    assert runtime.llm_opts[:api_key] == "routed-secret"
    assert_received {:runtime_credential_event, event, routed}
    assert event.request == %{credential_id: credential.id}
    assert event.next_hop.destination == :engine
    assert event.actor == @execution_actor
    assert event.opts[:action] == :resolve_ai_runtime_credential
    assert event.opts[:confidential] == true
    refute inspect(routed) =~ "routed-secret"
  end

  test "lifecycle config propagates Engine unavailability" do
    credential = ai_credential_fixture(%{api_key: "stored-secret"})
    Process.put(:runtime_credential_response, {:error, {:service_unavailable, :engine}})
    on_exit(fn -> Process.delete(:runtime_credential_response) end)

    agent = %ConfiguredAgent{
      job: "Lifecycle",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      credential_id: credential.id,
      advanced_options: %{}
    }

    assert Factory.runtime_config(agent,
             actor: @execution_actor,
             node_router_module: RuntimeCredentialRouter
           ) == {:error, {:service_unavailable, :engine}}
  end

  test "lifecycle config accepts an explicit missing runtime credential response without using attached secrets" do
    credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://factory-nil.invalid/v1",
        api_key: "factory-nil-attached-secret"
      })

    agent = %ConfiguredAgent{
      job: "Nil credential inspection",
      model: "gpt-4.1-mini",
      enabled_tool_keys: [],
      enabled_skill_ids: [],
      credential_id: credential.id,
      credential: credential,
      temperature: 0.23,
      advanced_options: %{}
    }

    with_runtime_credential_response({:ok, nil}, fn ->
      assert {:ok, runtime} =
               Factory.runtime_config(agent,
                 actor: @execution_actor,
                 node_router_module: RuntimeCredentialRouter
               )

      assert runtime.system_prompt ==
               "Nil credential inspection\n\n" <> InputPrompt.system_instruction()

      assert runtime.llm_opts[:temperature] == 0.23
      assert runtime.execution_actor == @execution_actor
      assert runtime.tool_context.actor == @execution_actor
      refute Map.has_key?(runtime, :credential_dependency)
      refute runtime.llm_opts[:api_key] == "factory-nil-attached-secret"
      refute runtime.llm_opts[:base_url] == "https://factory-nil.invalid/v1"

      control_agent = %{agent | credential_id: nil, credential: nil}

      assert {:ok, control_runtime} =
               Factory.runtime_config(control_agent, actor: @execution_actor)

      assert runtime == control_runtime

      assert_received {:runtime_credential_event, event, routed}
      assert event.request == %{credential_id: credential.id}
      assert event.next_hop.destination == :engine
      assert event.actor == @execution_actor
      assert event.opts[:action] == :resolve_ai_runtime_credential
      assert event.opts[:confidential] == true
      assert routed.response == {:ok, nil}
      refute_received {:runtime_credential_event, _, _}
    end)
  end

  test "lifecycle config rejects malformed Engine credential responses verbatim" do
    agent = %ConfiguredAgent{
      credential_id: 73,
      job: "Rejected runtime",
      enabled_tool_keys: [],
      enabled_skill_ids: [],
      advanced_options: %{}
    }

    responses = [
      :unexpected_response,
      nil,
      {:ok, %{}},
      {:ok, %{credential: %{id: 73}, resolved_credential: nil}},
      {:ok, %{credential: "invalid-provider", resolved_credential: %{}}}
    ]

    Enum.each(responses, fn response ->
      with_runtime_credential_response(response, fn ->
        assert Factory.runtime_config(agent,
                 actor: @execution_actor,
                 node_router_module: RuntimeCredentialRouter
               ) == {:error, {:invalid_runtime_credential_response, response}}

        assert_received {:runtime_credential_event, event, routed}
        assert event.request == %{credential_id: 73}
        assert event.next_hop.destination == :engine
        assert event.actor == @execution_actor
        assert event.opts[:action] == :resolve_ai_runtime_credential
        assert event.opts[:confidential] == true
        assert routed.response == response
        refute_received {:runtime_credential_event, _, _}
      end)
    end)
  end

  property "purported successful responses with non-map resolved credentials are rejected" do
    agent = %ConfiguredAgent{
      credential_id: 73,
      job: "Rejected runtime",
      enabled_tool_keys: [],
      enabled_skill_ids: [],
      advanced_options: %{}
    }

    generator =
      one_of([
        integer(-5..5),
        boolean(),
        string(:alphanumeric, max_length: 24),
        list_of(integer(-5..5), max_length: 3),
        constant(nil)
      ])

    check all(bad <- generator, max_runs: 25) do
      response = {:ok, %{credential: %{id: 73}, resolved_credential: bad}}

      with_runtime_credential_response(response, fn ->
        assert Factory.runtime_config(agent,
                 actor: @execution_actor,
                 node_router_module: RuntimeCredentialRouter
               ) == {:error, {:invalid_runtime_credential_response, response}}

        assert_received {:runtime_credential_event, event, routed}
        assert event.request == %{credential_id: 73}
        assert event.next_hop.destination == :engine
        assert event.actor == @execution_actor
        assert event.opts[:action] == :resolve_ai_runtime_credential
        assert event.opts[:confidential] == true
        assert routed.response == response
        refute_received {:runtime_credential_event, _, _}
      end)
    end
  end

  defmodule MCPProbeTool do
    use Jido.Action,
      name: "mcp_probe_tool",
      description: "Probe MCP runtime merge",
      schema: Zoi.object(%{value: Zoi.string() |> Zoi.optional()})

    @impl true
    def run(_params, _context), do: {:ok, %{ok: true}}
  end

  describe "tool_timeout_ms/1" do
    test "takes the max timeout declared by the enabled tool modules" do
      expected = max(SearchKnowledgeBase.tool_timeout_ms(), Browsing.tool_timeout_ms())

      assert Factory.tool_timeout_ms([SearchKnowledgeBase, Browsing]) == expected
      assert Factory.tool_timeout_ms([Browsing, SearchKnowledgeBase]) == expected
    end

    test "knowledge base search declares a 120-second execution budget" do
      assert SearchKnowledgeBase.tool_timeout_ms() == 120_000
      assert Factory.tool_timeout_ms([SearchKnowledgeBase]) == 120_000
    end

    test "returns nil when no enabled tool declares a timeout" do
      assert Factory.tool_timeout_ms([MCPProbeTool]) == nil
    end

    test "returns nil for an empty tool list" do
      assert Factory.tool_timeout_ms([]) == nil
    end
  end

  test "strategy_opts does not include model option" do
    refute Keyword.has_key?(Factory.strategy_opts(), :model)
  end

  test "declares MCP runtime plugins and actions" do
    plugins = Factory.plugins()
    actions = Factory.actions()

    assert Jido.MCP.Plugins.MCP in plugins
    assert Jido.MCP.JidoAI.Plugins.MCPAI in plugins
    refute Zaq.Agent.MediaResultTransformer in plugins

    assert Jido.MCP.Actions.ListTools in actions
    assert Jido.MCP.JidoAI.Actions.SyncToolsToAgent in actions
    assert Jido.MCP.JidoAI.Actions.UnsyncToolsFromAgent in actions
  end

  test "Factory sampling is owned by the agent and remains independent of global changes" do
    for {global_temperature, global_top_p} <- [{1.2, 0.6}, {0.7, 0.4}] do
      Zaq.System.set_config("llm.temperature", global_temperature)
      Zaq.System.set_config("llm.top_p", global_top_p)

      for {agent, temperature, top_p} <- [
            {%ConfiguredAgent{}, 0.0, 0.9},
            {%ConfiguredAgent{temperature: 0.25, top_p: 0.8}, 0.25, 0.8}
          ] do
        agent = %{
          agent
          | job: "Sampling",
            advanced_options: %{"temperature" => 1.9, "top_p" => 0.1, "max_tokens" => 40}
        }

        assert {:ok, runtime} = Factory.runtime_config(agent, actor: @execution_actor)
        assert runtime.llm_opts[:temperature] == temperature
        assert runtime.llm_opts[:top_p] == top_p
        assert runtime.llm_opts[:max_tokens] == 4_096
        refute Keyword.has_key?(runtime.llm_opts, :api_key)
      end
    end
  end

  test "ask_with_config returns unknown tools error before runtime call" do
    configured_agent = %Agent.ConfiguredAgent{enabled_tool_keys: ["files.missing"]}

    assert {:error, {:unknown_tools, ["files.missing"]}} =
             Factory.ask_with_config(:unused_server, "hello", configured_agent)
  end

  test "runtime_config returns unknown tools error for invalid selection" do
    configured_agent = %Agent.ConfiguredAgent{enabled_tool_keys: ["files.missing"]}

    assert {:error, {:unknown_tools, ["files.missing"]}} =
             Factory.runtime_config(configured_agent)
  end

  # The Step 4 + 5 seam, end to end through runtime_config: an agent with a skill gets a
  # progressive INDEX prompt (name + description, no body) AND the load_skill tool wired in
  # alongside its provisioned tools — the two halves that make progressive disclosure work.
  test "runtime_config wires the skill index and load_skill together, with no body in the prompt" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "kb-skill",
        description: "Knowledge base usage",
        body: "Always search the knowledge base before answering.",
        provided_tool_keys: ["answering.search_knowledge_base"]
      })

    configured_agent = %Agent.ConfiguredAgent{
      job: "You are a ZAQ agent.",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id],
      credential: nil
    }

    {:ok, [kb_tool]} = Registry.resolve_modules(["answering.search_knowledge_base"])

    assert {:ok, config} = Factory.runtime_config(configured_agent)

    # The skill's provisioned tool AND load_skill are both installed.
    assert kb_tool in config.tools
    assert LoadSkill in config.tools
    assert LoadResource in config.tools

    # The prompt is the index: name + description present, body ABSENT.
    assert config.system_prompt =~ "You are a ZAQ agent."
    assert config.system_prompt =~ "kb-skill"
    assert config.system_prompt =~ "Knowledge base usage"
    assert config.system_prompt =~ "load_skill"
    assert config.tool_context[LoadSkill.context_skills_key()]["kb-skill"]
    resource_policy = config.tool_context[Resources.context_policy_key()]
    assert resource_policy.binary == :allow
    assert resource_policy.max_file_bytes == 5 * 1024 * 1024
    assert resource_policy.max_text_bytes == 262_144
    refute config.system_prompt =~ "Always search the knowledge base before answering."
  end

  test "runtime_config renders an index for a blank job without a leading blank line" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "private-skill",
        description: "Private skill description",
        body: "Private skill body.",
        provided_tool_keys: []
      })

    configured_agent = %ConfiguredAgent{
      job: "",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id],
      credential: nil
    }

    assert {:ok, config} = Factory.runtime_config(configured_agent)
    assert config.system_prompt =~ "private-skill"
    assert config.system_prompt =~ "Private skill description"
    assert config.system_prompt =~ "load_skill"
    refute config.system_prompt =~ "Private skill body."
    refute String.starts_with?(config.system_prompt, "\n\n")
  end

  test "runtime_config index size does not grow with skill bodies" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "bounded-index",
        description: "Instructions for a bounded index.",
        body: "Small body.",
        allowed_tools: ["Read", "Bash"]
      })

    agent = %ConfiguredAgent{
      job: "Job.",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id],
      credential: nil
    }

    assert {:ok, small} = Factory.runtime_config(agent)

    assert small.tool_context[LoadSkill.context_skills_key()]["bounded-index"].allowed_tools ==
             ["Read", "Bash"]

    {:ok, _} = Skills.update_skill(skill, %{body: String.duplicate("x", 50_000)})
    assert {:ok, large} = Factory.runtime_config(agent)
    assert large.system_prompt == small.system_prompt
  end

  test "runtime_config keeps the bare job when the only attached skill is invalid" do
    {:ok, skill} =
      Skills.create_skill(%{name: "legacy-skill", description: "Legacy skill.", body: "Body."})

    Repo.query!("UPDATE agent_skills SET name = 'Bad Name' WHERE id = $1", [skill.id])

    agent = %ConfiguredAgent{
      job: "Job.",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id],
      credential: nil
    }

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, config} = Factory.runtime_config(agent)
      assert config.system_prompt == "Job.\n\n" <> InputPrompt.system_instruction()
    end)
  end

  test "runtime_config ignores inactive and ghost skills" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "disabled-skill",
        description: "What this skill does, and when to use it.",
        body: "Should not appear.",
        active: false,
        provided_tool_keys: ["answering.search_knowledge_base"]
      })

    configured_agent = %Agent.ConfiguredAgent{
      job: "Plain job.",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id, 999_999],
      credential: nil
    }

    assert {:ok, config} = Factory.runtime_config(configured_agent)
    assert config.tools == []
    assert config.system_prompt == "Plain job.\n\n" <> InputPrompt.system_instruction()
  end

  test "runtime_config returns standard config fields when max iterations is unset" do
    configured_agent = %Agent.ConfiguredAgent{enabled_tool_keys: [], credential: nil}

    assert {:ok, config} = Factory.runtime_config(configured_agent)
    assert is_list(config.llm_opts)
    assert config.system_prompt == InputPrompt.system_instruction()

    assert config.context_window == %{
             max_context_tokens: 5_000,
             safety_margin: 0.05,
             tokens_per_character: 0.5
           }
  end

  test "runtime_config carries configured model context window" do
    configured_agent = %Agent.ConfiguredAgent{
      enabled_tool_keys: [],
      credential: nil,
      model_max_context_tokens: 128_000
    }

    assert {:ok, config} = Factory.runtime_config(configured_agent)
    assert config.context_window.max_context_tokens == 128_000
    assert config.context_window.tokens_per_character == 0.5
  end

  test "runtime_config preserves generation reservation without reasoning for a non-chat model" do
    credential =
      ai_credential_fixture(%{
        provider: "google",
        endpoint: "https://generativelanguage.googleapis.com/v1beta",
        api_key: "test-google-key"
      })

    agent = %ConfiguredAgent{
      job: "Inspect an existing agent",
      model: "gemini-embedding-2",
      credential_id: credential.id,
      credential: credential,
      model_max_context_tokens: 8_192,
      generation_max_tokens: 2_048,
      reasoning_budget_tokens: 1_024,
      advanced_options: %{"max_tokens" => 64}
    }

    assert {:error, :model_not_supported} = Agent.runtime_provider_for_agent(agent)
    assert {:ok, config} = Factory.runtime_config(agent)
    assert Keyword.get_values(config.llm_opts, :max_tokens) == [2_048]
    refute Keyword.has_key?(config.llm_opts, :reasoning_token_budget)
    refute Keyword.has_key?(config.llm_opts, :reasoning_effort)
  end

  test "runtime_config does not expose max iterations directly" do
    configured_agent = %Agent.ConfiguredAgent{
      enabled_tool_keys: [],
      credential: nil,
      max_iterations: 2
    }

    assert {:ok, config} = Factory.runtime_config(configured_agent)
    refute Map.has_key?(config, :max_iterations)
  end

  test "Jido ReAct start schema preserves request max iterations" do
    instruction = %Jido.Instruction{
      action: :ai_react_start,
      params: %{query: "hello", request_id: "req-1", max_iterations: 2}
    }

    normalized =
      Jido.Agent.Strategy.normalize_instruction(
        Jido.AI.Reasoning.ReAct.Strategy,
        instruction,
        %{}
      )

    assert normalized.params.max_iterations == 2
  end

  test "ask_with_config builds llm opts across option-key and credential branches" do
    credential =
      ai_credential_fixture(%{
        name: "Factory Branch Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        api_key: nil
      })

    configured_agent = %Agent.ConfiguredAgent{
      job: "job",
      model: "gpt-4.1-mini",
      credential_id: credential.id,
      credential: nil,
      enabled_tool_keys: [],
      advanced_options: %{123 => "ignored", "non_existing" => true, temperature: 0.11}
    }

    assert {:error, _reason} = Factory.ask_with_config(:invalid_server, "hello", configured_agent)
  end

  test "ask_with_config handles nil credential and non-map advanced options" do
    configured_agent = %Agent.ConfiguredAgent{
      job: "job",
      model: "gpt-4.1-mini",
      credential: nil,
      enabled_tool_keys: [],
      advanced_options: "not_a_map"
    }

    assert {:error, _reason} = Factory.ask_with_config(:invalid_server, "hello", configured_agent)
  end

  test "ask_with_config executes end-to-end with server runtime config" do
    handler = fn conn, body ->
      payload = Jason.decode!(body)

      assert payload["model"] == "gpt-4.1-mini"

      {200, streamed_reply(conn.request_path, "Factory reply", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Factory Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "factory-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Factory Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: ["web.browsing"],
        conversation_enabled: false,
        active: true,
        advanced_options: %{"temperature" => 0.33, "this_option_does_not_exist" => true}
      })

    on_exit(fn ->
      _ = ServerManager.stop_server(configured_agent)
    end)

    incoming = %Incoming{content: "hello", channel_id: "bo-test", provider: :web}

    assert {:ok, server} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, status} = Jido.AgentServer.status(server)

    assert status.raw_state.runtime_config.system_prompt ==
             configured_agent.job <> "\n\n" <> InputPrompt.system_instruction()

    assert is_list(status.raw_state.runtime_config.llm_opts)
    assert Browsing in status.raw_state.runtime_config.tools

    assert Factory.tool_timeout_ms(status.raw_state.runtime_config.tools) ==
             Browsing.tool_timeout_ms()

    assert {:ok, request} =
             Factory.ask_with_config(server, incoming.content, configured_agent, timeout: 35_000)

    assert {:ok, answer} = Factory.await(request, timeout: 45_000)
    assert is_binary(answer)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000
    assert body =~ "gpt-4.1-mini"
    assert body =~ configured_agent.job

    assert {:ok, status} = Jido.AgentServer.status(server)

    assert get_in(status.raw_state, [:__strategy__, :config, :system_prompt]) ==
             configured_agent.job <> "\n\n" <> InputPrompt.system_instruction()

    assert {:ok, second_request} =
             Factory.ask_with_config(server, incoming.content, configured_agent, timeout: 35_000)

    assert {:ok, second_answer} = Factory.await(second_request, timeout: 45_000)
    assert is_binary(second_answer)

    assert_receive {:openai_request, "POST", "/v1/responses", "", second_body}, 1_000
    assert second_body =~ configured_agent.job
    assert second_body =~ "Input context annotations describe user messages only"

    assert {:ok, status} = Jido.AgentServer.status(server)

    assert get_in(status.raw_state, [:__strategy__, :config, :system_prompt]) ==
             configured_agent.job <> "\n\n" <> InputPrompt.system_instruction()
  end

  test "ask_with_config normalizes an invalid tool context before asking" do
    handler = fn conn, body ->
      payload = Jason.decode!(body)

      assert payload["model"] == "gpt-4.1-mini"

      {200, streamed_reply(conn.request_path, "Factory reply", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Invalid Tool Context Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "factory-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Invalid Tool Context Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    on_exit(fn -> _ = ServerManager.stop_server(configured_agent) end)

    assert {:ok, server} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, request} =
             Factory.ask_with_config(server, "hello", configured_agent,
               tool_context: :invalid,
               timeout: 35_000
             )

    assert {:ok, answer} = Factory.await(request, timeout: 45_000)
    assert is_binary(answer)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000
    assert body =~ "gpt-4.1-mini"
    assert body =~ configured_agent.job
  end

  test "an explicit nil actor cannot fall back to the runtime actor for scheduling" do
    assert_explicit_invalid_schedule_actor(nil, "nil-actor")
  end

  test "an explicit non-map actor cannot fall back to the runtime actor for scheduling" do
    assert_explicit_invalid_schedule_actor("invalid-actor", "non-map-actor")
  end

  test "ask_with_config keeps stored LLM options authoritative while refreshing prompt" do
    # Structural runtime config belongs to the server. A per-request agent value may refresh
    # prompt text, but must not hot-apply model/provider/LLM options.
    handler = fn conn, _body ->
      {200, streamed_reply(conn.request_path, "ok", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    previous_temperature = Zaq.System.get_config("llm.temperature")
    Zaq.System.set_config("llm.temperature", "0.11")

    on_exit(fn ->
      Zaq.System.set_config("llm.temperature", previous_temperature)
    end)

    credential =
      ai_credential_fixture(%{
        name: "Prompt Override Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "prompt-override-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Prompt Override Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "original system prompt",
        temperature: 0.11,
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    on_exit(fn ->
      _ = ServerManager.stop_server(configured_agent)
    end)

    server_id = "configured_agent_#{configured_agent.id}"

    {:ok, server} =
      ServerManager.ensure_server(configured_agent, server_id, nil, actor: @execution_actor)

    assert {:ok, status} = Jido.AgentServer.status(server)
    assert status.raw_state.runtime_config.llm_opts[:temperature] == 0.11

    Zaq.System.set_config("llm.temperature", "0.91")

    # Override job — simulates Executor.apply_system_prompt_override/2 substituting
    # per-run template variables before calling ask_with_config.
    overridden_agent = %{
      configured_agent
      | job: "personalized prompt for John at Acme"
    }

    assert {:ok, request} =
             Factory.ask_with_config(server, "hello", overridden_agent, timeout: 35_000)

    assert {:ok, _answer} = Factory.await(request, timeout: 45_000)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000

    # The overridden prompt must appear in the request — not the original DB prompt.
    assert body =~ "personalized prompt for John at Acme"
    refute body =~ "original system prompt"

    assert {:ok, status_after} = Jido.AgentServer.status(server)
    assert status_after.raw_state.runtime_config.llm_opts[:temperature] == 0.11
  end

  test "ask_with_config refreshes current skill edits without replacing structural config" do
    handler = fn conn, _body ->
      {200, streamed_reply(conn.request_path, "ok", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Skill Refresh Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "skill-refresh-key"
      })

    {:ok, skill} =
      Skills.create_skill(%{
        name: "refresh-skill",
        description: "Old description",
        body: "Old body.",
        provided_tool_keys: []
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Skill Refresh Agent #{System.unique_integer([:positive])}",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        enabled_skill_ids: [skill.id]
      })

    on_exit(fn -> _ = ServerManager.stop_server(configured_agent) end)

    {:ok, server} =
      ServerManager.ensure_server(
        configured_agent,
        "configured_agent_#{configured_agent.id}",
        nil,
        actor: @execution_actor
      )

    {:ok, _updated} =
      Skills.update_skill(skill, %{description: "New description", body: "New body."})

    assert {:ok, request} =
             Factory.ask_with_config(server, "hello", configured_agent, timeout: 35_000)

    assert {:ok, _answer} = Factory.await(request, timeout: 45_000)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000
    assert body =~ "New description"
    refute body =~ "Old description"
    refute body =~ "New body."
  end

  test "ask_with_config fails closed instead of rebuilding missing server runtime config" do
    server =
      start_supervised!(
        {Jido.AgentServer,
         agent: Factory,
         jido: Zaq.Agent.Jido,
         registry: Jido.registry_name(Zaq.Agent.Jido),
         initial_state: %{execution_actor: @execution_actor}}
      )

    configured_agent = %ConfiguredAgent{
      job: "No runtime fallback",
      enabled_tool_keys: [],
      credential: nil
    }

    assert {:error, :missing_runtime_config} =
             Factory.ask_with_config(server, "hello", configured_agent)
  end

  test "ask_with_config fails before native skill inspection when runtime config is missing" do
    {:ok, skill} =
      Skills.create_skill(%{
        name: "tool-sync-skill",
        description: "Needs native loader",
        body: "Use the loader.",
        provided_tool_keys: []
      })

    configured_agent = %ConfiguredAgent{
      job: "You are a helper",
      enabled_tool_keys: [],
      enabled_skill_ids: [skill.id],
      credential: nil
    }

    assert {:error, :missing_runtime_config} =
             Factory.ask_with_config(:missing_factory_server, "hello", configured_agent)
  end

  # End-to-end progressive disclosure through ServerManager + the real request path: the
  # prompt sent to the model is the INDEX (name + description, no body) and both the skill's
  # provisioned tool and load_skill are on the wire — so the model can open the skill on
  # demand rather than being handed its body eagerly.
  test "ask_with_config sends an index-only prompt plus the load_skill tool, not the body" do
    handler = fn conn, _body ->
      {200, streamed_reply(conn.request_path, "Skill-aware reply", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Skill E2E Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "factory-key"
      })

    {:ok, skill} =
      Skills.create_skill(%{
        name: "e2e-sleep-skill",
        description: "Sleeping on demand",
        body: "When asked to wait, always use the sleep tool.",
        provided_tool_keys: ["basic.sleep"]
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Skill E2E Agent #{System.unique_integer([:positive])}",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        enabled_skill_ids: [skill.id]
      })

    on_exit(fn ->
      _ = ServerManager.stop_server(configured_agent)
    end)

    assert {:ok, server} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, status} = Jido.AgentServer.status(server)
    prompt = status.raw_state.runtime_config.system_prompt

    # Index: job + name + description + the load instruction; body ABSENT.
    assert prompt =~ configured_agent.job
    assert prompt =~ "e2e-sleep-skill"
    assert prompt =~ "Sleeping on demand"
    assert prompt =~ "load_skill"
    refute prompt =~ "When asked to wait, always use the sleep tool."

    assert {:ok, request} =
             Factory.ask_with_config(server, "please wait a moment", configured_agent,
               timeout: 35_000
             )

    assert {:ok, answer} = Factory.await(request, timeout: 45_000)
    assert is_binary(answer)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000
    # Both tools are on the wire; the skill body is NOT eagerly sent.
    assert body =~ "load_skill"
    assert body =~ "sleep_action"
    refute body =~ "When asked to wait, always use the sleep tool."
  end

  test "ask_with_config merges DB tools with runtime-synced MCP tools" do
    handler = fn conn, _body ->
      {200, streamed_reply(conn.request_path, "Factory reply", "gpt-4.1-mini")}
    end

    {child_spec, endpoint} = OpenAIStub.server(handler, self())
    start_supervised!(child_spec)

    credential =
      ai_credential_fixture(%{
        name: "Factory Merge Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: endpoint,
        api_key: "factory-merge-key"
      })

    {:ok, configured_agent} =
      Agent.create_agent(%{
        name: "Factory Merge Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are a helper",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: ["basic.sleep"],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    on_exit(fn ->
      _ = ServerManager.stop_server(configured_agent)
    end)

    assert {:ok, server} =
             ServerManager.ensure_server(
               configured_agent,
               "configured_agent_#{configured_agent.id}",
               nil,
               actor: @execution_actor
             )

    assert {:ok, _agent} = Jido.AI.register_tool(server, MCPProbeTool)

    assert {:ok, %{request: request}} =
             Factory.ask_with_config(server, "hello", configured_agent, timeout: 35_000)

    assert {:ok, _answer} = Factory.await(request, timeout: 45_000)

    assert_receive {:openai_request, "POST", "/v1/responses", "", body}, 1_000
    assert body =~ "mcp_probe_tool"
    assert body =~ "sleep_action"
  end

  test "build_initial_context returns empty context for non-scoped server ids" do
    configured_agent = %ConfiguredAgent{model_max_context_tokens: 5_000}

    result = Factory.build_initial_context(configured_agent, "configured_agent_123")

    assert %AIContext{} = result
    assert AIContext.empty?(result)
  end

  test "build_initial_context treats runtime server ids as opaque" do
    configured_agent = %ConfiguredAgent{model_max_context_tokens: 5_000}

    result = Factory.build_initial_context(configured_agent, "agent:scope:web:conv:anything")

    assert %AIContext{} = result
    assert AIContext.empty?(result)
  end

  test "build_initial_context returns a supplied context as-is (skips history loading)" do
    configured_agent = %ConfiguredAgent{model_max_context_tokens: 5_000}

    # A per-step workflow scope loads no DB history; RunAgent supplies the agent's
    # entire starting context pre-built, so Factory uses it verbatim.
    context =
      AIContext.new()
      |> AIContext.append_messages([
        %{role: "user", content: "Company summary: Acme builds widgets."},
        %{role: "assistant", content: "Understood."}
      ])

    result =
      Factory.build_initial_context(
        configured_agent,
        "agent:workflow:run:abc:step:4",
        context
      )

    assert result == context
    assert AIContext.length(result) == 2

    messages = AIContext.to_messages(result)
    assert Enum.any?(messages, &(&1.role == :user and &1.content =~ "Acme builds widgets"))
    assert Enum.any?(messages, &(&1.role == :assistant and &1.content =~ "Understood"))
  end

  test "build_initial_context with nil context loads history (empty for a per-step scope)" do
    configured_agent = %ConfiguredAgent{model_max_context_tokens: 5_000}

    result =
      Factory.build_initial_context(configured_agent, "agent:workflow:run:abc:step:4", nil)

    assert %AIContext{} = result
    assert AIContext.empty?(result)
  end

  test "build_initial_context loads history from an explicit conversation binding" do
    configured_agent = %ConfiguredAgent{model_max_context_tokens: 5_000}

    {:ok, conversation} =
      Conversations.create_conversation(%{channel_type: "bo", channel_user_id: "7"})

    {:ok, _message} =
      Conversations.add_message(conversation, %{role: "user", content: "Remember this"})

    result =
      Factory.build_initial_context(
        configured_agent,
        "an:opaque:runtime:name",
        nil,
        %{conversation_id: conversation.id}
      )

    assert Enum.any?(AIContext.to_messages(result), &(&1.content =~ "Remember this"))
  end

  defp with_runtime_credential_response(response, fun) do
    absent = make_ref()
    previous = Process.get(:runtime_credential_response, absent)
    Process.put(:runtime_credential_response, response)

    try do
      fun.()
    after
      if previous == absent do
        Process.delete(:runtime_credential_response)
      else
        Process.put(:runtime_credential_response, previous)
      end
    end
  end

  defp assert_explicit_invalid_schedule_actor(actor, scope) do
    scope = "#{scope}-#{Ecto.UUID.generate()}"
    schedule_id = "factory:#{scope}"

    routes = [
      %{
        match: fn _message -> true end,
        tool: "schedule_action",
        arguments: fn _message ->
          %{
            schedule_id: schedule_id,
            action_key: "basic.increment",
            params: %{value: 1},
            scheduled_at:
              DateTime.utc_now()
              |> DateTime.add(3_600, :second)
              |> DateTime.to_iso8601()
          }
        end
      }
    ]

    {child, endpoint} =
      ToolCallingLLMStub.server(routes, final_response: "Schedule rejected.")

    start_supervised!(child)

    agent =
      IntegrationAgent.create!(
        endpoint,
        scope,
        "Schedule the requested action.",
        ["workflow.schedule_action", "basic.increment"]
      )

    runtime_actor = scheduling_actor(agent)

    assert {:ok, server} =
             ServerManager.ensure_server(
               agent,
               "#{agent.name}:#{scope}",
               nil,
               actor: runtime_actor
             )

    assert {:ok, request} =
             Factory.ask_with_config(server, "Schedule an increment.", agent,
               tool_context: %{actor: actor},
               timeout: 35_000
             )

    assert {:ok, "Schedule rejected."} = Factory.await(request, timeout: 45_000)
    assert_receive {:llm_tool_call, "schedule_action", %{"schedule_id" => ^schedule_id}}, 5_000

    assert_receive {:llm_tool_result, "schedule_action", %{"ok" => false, "error" => error}},
                   5_000

    assert inspect(error) =~ "action_not_authorized"

    refute Repo.exists?(
             from job in Oban.Job,
               where: job.worker == ^inspect(Worker),
               where: fragment("?->>'schedule_id' = ?", job.args, ^schedule_id)
           )
  end

  defp streamed_reply("/v1/chat/completions", text, model) do
    chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{"content" => text}, "finish_reason" => nil}]
      })

    done_chunk =
      Jason.encode!(%{
        "id" => "chatcmpl-test",
        "object" => "chat.completion.chunk",
        "model" => model,
        "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 1, "total_tokens" => 6}
      })

    "data: #{chunk}\n\ndata: #{done_chunk}\n\ndata: [DONE]\n\n"
  end

  defp streamed_reply(_path, text, model) do
    delta_event = Jason.encode!(%{"delta" => text})

    completed_event =
      Jason.encode!(%{
        "response" => %{
          "id" => "resp_test",
          "model" => model,
          "usage" => %{"input_tokens" => 5, "output_tokens" => 1, "total_tokens" => 6}
        }
      })

    [
      "event: response.output_text.delta\n",
      "data: #{delta_event}\n\n",
      "event: response.completed\n",
      "data: #{completed_event}\n\n"
    ]
    |> IO.iodata_to_binary()
  end
end
