defmodule ZaqWeb.Live.BO.AI.AgentsLiveTest do
  use ZaqWeb.ConnCase

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  alias Ecto.Changeset
  alias Jido.AI.Context, as: AIContext
  alias Jido.AI.Reasoning.ReAct.Config
  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Agent.ContextWindow.RequestTransformer
  alias Zaq.Agent.Factory
  alias Zaq.Agent.MCP
  alias Zaq.Agent.ProviderModels
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Skills
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.IncomingMessageRoutingRule
  alias Zaq.Repo
  alias Zaq.System, as: ZaqSystem
  alias ZaqWeb.Live.BO.AI.AgentsLive

  defmodule TokenBudgetGoogleModels do
    alias Zaq.Agent.ProviderModels.Adapter

    @budget_bounds %{
      "gemini-2.5-pro" => %{min: 128, max: 32_768},
      "gemini-2.5-flash" => %{max: 24_576}
    }

    def models(:google) do
      Adapter.models(:google)
      |> Enum.filter(&Map.has_key?(@budget_bounds, &1.id))
      |> Enum.map(fn model ->
        capabilities =
          Map.put(model.capabilities || %{}, :reasoning, %{
            enabled: true,
            token_budget: Map.fetch!(@budget_bounds, model.id)
          })

        %{
          model
          | capabilities: capabilities,
            limits: %{context: 1_048_576, output: 65_536},
            deprecated: false,
            retired: false
        }
      end)
    end

    def models(provider), do: Adapter.models(provider)
    def available_models, do: []
    defdelegate provider(provider), to: Adapter
    defdelegate parse_provider(provider), to: Adapter
    defdelegate model(spec), to: Adapter
  end

  defmodule CredentialDiscoveredModels do
    alias Zaq.Agent.ProviderModels.Adapter

    def available_models(opts) do
      if opts[:scope] == :openai and Keyword.has_key?(opts, :api_key),
        do: ["openai:credential-only"],
        else: Adapter.available_models(opts)
    end

    def model("openai:credential-only") do
      LLMDB.Model.new(%{
        provider: :openai,
        id: "credential-only",
        limits: %{context: 16_000, input: 128, output: 8_000},
        capabilities: %{
          reasoning: %{enabled: true, effort: %{supported: true, values: ["low", "high"]}}
        }
      })
    end

    def model(spec), do: Adapter.model(spec)
    defdelegate models(provider), to: Adapter
    defdelegate provider(provider), to: Adapter
    defdelegate parse_provider(provider), to: Adapter
  end

  defmodule WarningRuntimeSync do
    def sync_agent_runtime(_agent, _server_ref, _opts) do
      {:ok,
       %{
         tools: %{added_tools: [], removed_tools: []},
         mcp: %{warnings: [%{endpoint_id: 1, reason: :boom}]}
       }}
    end
  end

  defmodule StubNodeRouter do
    def dispatch(event) do
      response = Process.get(:agents_live_dispatch_response)

      if is_function(response, 1) do
        %{event | response: response.(event)}
      else
        %{event | response: response}
      end
    end
  end

  defmodule StubConfig do
    def get(:zaq, :agents_live_node_router_module, _default, _opts), do: StubNodeRouter
    def get(app, key, default, _opts), do: Application.get_env(app, key, default)
  end

  defp with_agents_live_router_response(response, fun) do
    previous_response = Process.get(:agents_live_dispatch_response)

    Process.put(:agents_live_dispatch_response, response)

    try do
      fun.()
    after
      case previous_response do
        nil -> Process.delete(:agents_live_dispatch_response)
        value -> Process.put(:agents_live_dispatch_response, value)
      end
    end
  end

  defp use_stub_config(socket), do: Phoenix.Component.assign(socket, :config, StubConfig)

  defp install_model_catalog(adapter) do
    previous = Application.fetch_env(:zaq, :provider_models_adapter)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:zaq, :provider_models_adapter, adapter)
        :error -> Application.delete_env(:zaq, :provider_models_adapter)
      end
    end)

    Application.put_env(:zaq, :provider_models_adapter, adapter)
  end

  defp stubbed_raw_socket(socket) do
    socket
    |> use_stub_config()
    |> then(fn socket -> %{socket | assigns: Map.put(socket.assigns, :flash, %{})} end)
  end

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = user_fixture(%{username: "agents-admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :services@localhost end)

    conn = init_test_session(conn, %{user_id: user.id})

    %{conn: conn}
  end

  test "renders agents page", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, html} = live(conn, ~p"/bo/agents")

    assert html =~ "AI Agents"
    assert has_element?(view, "#new-agent-button")
    refute has_element?(view, "#configured-agent-form")
    refute has_element?(view, "#agent-form-drawer")

    {ai_pos, _} = :binary.match(html, "section-ai")
    {data_pos, _} = :binary.match(html, "section-data")
    assert ai_pos < data_pos
  end

  test "modalities follow the selected credential/model and reset with the form", %{conn: conn} do
    credential = ai_credential_fixture(%{provider: "openai"})
    custom = ai_credential_fixture(%{provider: "custom", endpoint: "https://example.com/v1"})
    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    assert has_element?(view, "#agent-form-modalities", "Select a model to view modalities")

    attrs = %{
      "name" => "Modality draft",
      "job" => "Help",
      "credential_id" => to_string(credential.id),
      "model" => "gpt-4.1-mini",
      "advanced_options_json" => "{}"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})
    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Image"]))
    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Output: Text"]))

    render_change(view, "validate", %{
      "configured_agent" => %{attrs | "credential_id" => to_string(custom.id)}
    })

    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Unknown"]))
    refute has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Image"]))

    render_change(view, "validate", %{
      "configured_agent" => %{attrs | "model" => "not-in-catalog"}
    })

    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Output: Unknown"]))

    render_change(view, "validate", %{"configured_agent" => attrs})
    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Image"]))

    render_change(view, "validate", %{"configured_agent" => %{attrs | "model" => ""}})
    assert has_element?(view, "#agent-form-modalities", "Select a model to view modalities")

    render_click(element(view, "#close-agent-detail"))
    render_click(element(view, "#new-agent-button"))
    assert has_element?(view, "#agent-form-modalities", "Select a model to view modalities")
  end

  test "list and edit use the same modalities across refreshes, including unknown models", %{
    conn: conn
  } do
    credential = ai_credential_fixture(%{provider: "openai"})

    agents =
      for {name, model} <- [
            {"Vision one", "gpt-4.1-mini"},
            {"Vision two", "gpt-4.1-mini"},
            {"Unknown", "not-in-catalog"}
          ] do
        {:ok, agent} =
          Zaq.Agent.create_agent(%{
            name: name,
            job: "Help",
            credential_id: credential.id,
            model: model
          })

        agent
      end

    [first, second, unknown] = agents
    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    for agent <- [first, second] do
      assert has_element?(
               view,
               ~s(#agent-#{agent.id}-modalities button[aria-label="Input: Image"])
             )

      assert has_element?(
               view,
               ~s(#agent-#{agent.id}-modalities button[aria-label="Output: Text"])
             )
    end

    assert has_element?(
             view,
             ~s(#agent-#{unknown.id}-modalities button[aria-label="Input: Unknown"])
           )

    render_click(element(view, "#agent-row-#{first.id}"))
    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Image"]))
    render_click(element(view, "#close-agent-detail"))

    render_change(view, "filter", %{"filters" => %{"model" => "gpt-4.1-mini"}})
    assert has_element?(view, ~s(#agent-#{first.id}-modalities button[aria-label="Input: Image"]))
    refute has_element?(view, "#agent-#{unknown.id}-modalities")
  end

  test "shows form only after clicking new agent", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    refute has_element?(view, "#configured-agent-form")

    render_click(element(view, "#new-agent-button"))

    assert has_element?(view, "#configured-agent-form")
    assert has_element?(view, "#agent-form-drawer")
    assert render(view) =~ "Create Agent"
    assert render(view) =~ "Max number of iterations"
    assert render(view) =~ "Default: 10"
  end

  test "saving a model change refreshes the list modalities", %{conn: conn} do
    credential = ai_credential_fixture(%{provider: "openai"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Modality model change",
        job: "Help",
        model: "gpt-4o-mini",
        credential_id: credential.id
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    assert has_element?(view, ~s(#agent-#{agent.id}-modalities button[aria-label="Input: PDF"]))
    render_click(element(view, "#agent-row-#{agent.id}"))

    attrs = %{
      "name" => agent.name,
      "job" => agent.job,
      "credential_id" => to_string(credential.id),
      "model" => "gpt-5.2-pro",
      "advanced_options_json" => "{}"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})
    refute has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: PDF"]))
    assert has_element?(view, ~s(#agent-form-modalities button[aria-label="Input: Text"]))

    render_submit(view, "save", %{"configured_agent" => attrs})
    refute has_element?(view, ~s(#agent-#{agent.id}-modalities button[aria-label="Input: PDF"]))
    assert has_element?(view, ~s(#agent-#{agent.id}-modalities button[aria-label="Input: Text"]))
  end

  test "toggles job markdown preview", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "Preview Agent",
        "description" => "",
        "job" => "# Help well",
        "model" => "gpt-4.1-mini",
        "credential_id" => "",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    html =
      view
      |> element("button[phx-click='toggle_job_preview'][phx-value-mode='preview']", "Preview")
      |> render_click()

    assert html =~ ~s(id="configured-agent-job-input-preview")
    assert html =~ "Help well</h1>"

    html =
      view
      |> element("button[phx-click='toggle_job_preview'][phx-value-mode='write']", "Write")
      |> render_click()

    refute html =~ ~s(id="configured-agent-job-input-preview")
  end

  test "displays ghost tools with Removed badge when agent has stale tool keys", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Ghost Tool Agent #{System.unique_integer([:positive])}",
        job: "test job",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: []
      })

    Repo.update!(
      Ecto.Changeset.change(
        Repo.get!(Zaq.Agent.ConfiguredAgent, agent.id),
        enabled_tool_keys: ["removed.ghost_tool"]
      )
    )

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#agent-row-#{agent.id}"))

    html = render(view)
    assert html =~ "removed.ghost_tool"
    assert html =~ "Removed"
  end

  test "ghost tool can be removed and agent saved successfully", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Ghost Remove Agent #{System.unique_integer([:positive])}",
        job: "test job",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: []
      })

    Repo.update!(
      Ecto.Changeset.change(
        Repo.get!(Zaq.Agent.ConfiguredAgent, agent.id),
        enabled_tool_keys: ["removed.ghost_tool"]
      )
    )

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#agent-row-#{agent.id}"))
    assert has_element?(view, ~s([data-selected-tool-key="removed.ghost_tool"]))

    view
    |> element(
      ~s(#configured-agent-form button[phx-click="remove_tool"][phx-value-key="removed.ghost_tool"])
    )
    |> render_click()

    refute has_element?(view, ~s([data-selected-tool-key="removed.ghost_tool"]))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => agent.name,
        "job" => agent.job,
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(agent.credential_id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}"
      }
    )
    |> render_submit()

    assert render(view) =~ "Agent updated"
  end

  test "shows unselected tools in searchable add-tools modal", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))
    render_click(element(view, "#add-tools-button"))

    html = render(view)
    assert html =~ "Add tools"
    assert html =~ "Lua eval"
    assert html =~ "Search knowledge base"
    assert html =~ "Knowledge Base Overview"
  end

  test "renders MCP section above tools and supports add/remove", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, enabled_endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Enabled MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, _disabled_endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Disabled MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "disabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    html = render(view)
    {mcp_pos, _} = :binary.match(html, "MCP Endpoints")
    {tools_pos, _} = :binary.match(html, "Enabled Tools")
    assert mcp_pos < tools_pos

    render_click(element(view, "#add-mcp-button"))

    modal_html = render(view)
    assert modal_html =~ "Enabled MCP"
    refute modal_html =~ "Disabled MCP"

    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => to_string(enabled_endpoint.id)})

    assert has_element?(view, ~s([data-selected-mcp-endpoint-id="#{enabled_endpoint.id}"]))

    view
    |> element(
      "#configured-agent-form button[phx-click='remove_mcp'][phx-value-id='#{enabled_endpoint.id}']"
    )
    |> render_click()

    refute has_element?(view, ~s([data-selected-mcp-endpoint-id="#{enabled_endpoint.id}"]))
  end

  test "list hides delete button and shows status dot in name", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, active_agent} =
      Zaq.Agent.create_agent(%{
        name: "Active Dot Agent #{:erlang.unique_integer([:positive])}",
        description: "",
        job: "test",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    {:ok, inactive_agent} =
      Zaq.Agent.create_agent(%{
        name: "Inactive Dot Agent #{:erlang.unique_integer([:positive])}",
        description: "",
        job: "test",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: false,
        advanced_options: %{}
      })

    {:ok, view, html} = live(conn, ~p"/bo/agents")

    refute html =~ "Delete"
    assert has_element?(view, "#agent-row-#{active_agent.id} .zaq-status-dot--active")
    assert has_element?(view, "#agent-row-#{inactive_agent.id} .zaq-status-dot--inactive")
    assert html =~ "Conversation"
  end

  test "shows unknown-tools notice without disabling controls for an unlisted model", %{
    conn: conn
  } do
    credential =
      ai_credential_fixture(%{
        name: "Unsupported Model Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "not-a-real-model",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    html = render(view)

    assert html =~ "Tool-calling support could not be determined for this model."

    refute has_element?(view, "#add-tools-button[disabled]")
    refute has_element?(view, "#add-mcp-button[disabled]")
  end

  test "shows unsupported-tools indication and disables controls for confirmed metadata", %{
    conn: conn
  } do
    Zaq.UnsupportedModelFixture.install()

    credential =
      ai_credential_fixture(%{
        name: "Unsupported Model Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "novita_ai"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "model" => "qwen/qwen3-4b-fp8",
        "credential_id" => to_string(credential.id)
      }
    )
    |> render_change()

    html = render(view)

    assert html =~
             "Selected model does not support tool calling. MCP endpoints and tools are unavailable for this model."

    assert has_element?(view, "#add-tools-button[disabled]")
    assert has_element?(view, "#add-mcp-button[disabled]")
  end

  test "lists Codex models for OpenAI Codex agent credential", %{conn: conn} do
    credential =
      ai_credential_fixture(%{
        name: "Codex Agent Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai_codex",
        endpoint: "https://chatgpt.com/backend-api"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "Codex Agent",
        "description" => "",
        "job" => "Use Codex",
        "model" => "gpt-5.3-codex-spark",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    html = render(view)

    assert html =~ "gpt-5.3-codex-spark"
    assert has_element?(view, "#configured-agent-model-select")

    refute html =~
             "Selected model does not support tool calling. MCP endpoints and tools are unavailable for this model."

    refute has_element?(view, "#add-tools-button[disabled]")
    refute has_element?(view, "#add-mcp-button[disabled]")
  end

  test "clicking add MCP with no enabled endpoints shows quick message and settings link", %{
    conn: conn
  } do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, _disabled_endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Disabled MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "disabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_click(element(view, "#add-mcp-button"))

    html = render(view)
    assert html =~ "No active MCP endpoints found. Activate one in System Config."
    assert has_element?(view, ~s(a[href="/bo/system-config?tab=mcps"]))
  end

  test "clicking a row opens edit form", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Row Select Agent #{:erlang.unique_integer([:positive])}",
        description: "row",
        job: "You are row selected",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    assert has_element?(view, "#configured-agent-form")
    assert render(view) =~ "Edit Agent"
    assert render(view) =~ agent.name
  end

  test "edit form shows delete button", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Delete Button Agent #{:erlang.unique_integer([:positive])}",
        description: "delete",
        job: "Delete me",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    assert has_element?(view, "#delete-agent-button")
  end

  test "cannot delete agent when used in routing config and shows usage locations", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Delete Guard UI Agent #{:erlang.unique_integer([:positive])}",
        description: "delete",
        job: "Delete guarded",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    {:ok, config} =
      ChannelConfig.upsert_by_provider("mattermost", %{
        name: "MM",
        kind: "retrieval",
        url: "https://mattermost.example.com",
        token: "tok",
        enabled: true,
        settings: %{}
      })

    retrieval_channel =
      %RetrievalChannel{}
      |> RetrievalChannel.changeset(%{
        channel_config_id: config.id,
        channel_id: "guard-chan",
        channel_name: "Guard",
        team_id: "team-1",
        team_name: "Team",
        active: true
      })
      |> Repo.insert!()

    Repo.insert!(%IncomingMessageRoutingRule{
      channel_config_id: config.id,
      retrieval_channel_id: retrieval_channel.id,
      routing_mode: :agent,
      configured_agent_id: agent.id
    })

    previous_default_agent_id = ZaqSystem.get_global_default_agent_id()
    :ok = ZaqSystem.set_global_default_agent_id(nil)
    on_exit(fn -> ZaqSystem.set_global_default_agent_id(previous_default_agent_id) end)

    :ok = ZaqSystem.set_global_default_agent_id(agent.id)

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    view
    |> element("#delete-agent-button")
    |> render_click()

    assert render(view) =~ "incoming routing channel rule"
    assert render(view) =~ "incoming routing global default"
  end

  test "lists credential provider and sovereign status", %{conn: conn} do
    sovereign_credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        sovereign: true
      })

    {:ok, _agent} =
      Zaq.Agent.create_agent(%{
        name: "Provider Sovereign Agent #{:erlang.unique_integer([:positive])}",
        description: "",
        job: "Test",
        model: "gpt-4.1-mini",
        credential_id: sovereign_credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    {:ok, _view, html} = live(conn, ~p"/bo/agents")

    assert html =~ "openai"
    assert html =~ "Sovereign"
  end

  test "filters agents by sovereign status", %{conn: conn} do
    sovereign_credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        sovereign: true
      })

    standard_credential =
      ai_credential_fixture(%{
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        sovereign: false
      })

    sovereign_name = "Sovereign Agent #{:erlang.unique_integer([:positive])}"
    standard_name = "Standard Agent #{:erlang.unique_integer([:positive])}"

    {:ok, _} =
      Zaq.Agent.create_agent(%{
        name: sovereign_name,
        description: "",
        job: "Test",
        model: "gpt-4.1-mini",
        credential_id: sovereign_credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, _} =
      Zaq.Agent.create_agent(%{
        name: standard_name,
        description: "",
        job: "Test",
        model: "gpt-4.1-mini",
        credential_id: standard_credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> form("#agent-filters-form", %{
      "filters" => %{
        "name" => "",
        "model" => "",
        "conversation_enabled" => "all",
        "active" => "all",
        "sovereign" => "sovereign"
      }
    })
    |> render_change()

    html = render(view)
    assert html =~ sovereign_name
    refute html =~ standard_name
  end

  test "top-right close button closes form without persisting changes", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "Transient Agent",
        "description" => "",
        "job" => "",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "max_iterations" => "2",
        "idle_time_seconds" => "900",
        "active" => "true"
      }
    )
    |> render_change()

    render_click(element(view, "#close-agent-detail"))

    refute has_element?(view, "#configured-agent-form")
    refute Enum.any?(Zaq.Agent.list_agents(), &(&1.name == "Transient Agent"))
  end

  test "uses searchable select for model when provider has model options", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    assert has_element?(view, "#configured-agent-model-select")
  end

  test "populates model context window from selected model metadata", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "_target" => ["configured_agent", "model"],
      "configured_agent" => %{
        "name" => "Context Agent",
        "description" => "",
        "job" => "You are a helper",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    assert has_element?(
             view,
             ~s(input[name="configured_agent[model_max_context_tokens]"][value="1047576"])
           )

    assert has_element?(view, "#reset-model-context-tokens[disabled]")
  end

  test "previews and persists a generation reservation from the agent form", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    attrs = %{
      "name" => "Token Budget Agent",
      "job" => "You are a helper",
      "model" => "gpt-4.1-mini",
      "credential_id" => to_string(credential.id),
      "model_max_context_tokens" => "128000",
      "generation_max_tokens" => "6000",
      "advanced_options_json" => "{}"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})

    assert has_element?(
             view,
             ~s(#agent-token-budget input[type="range"][value="6000"][max="32768"])
           )

    assert has_element?(view, "#agent-token-budget-capacity", "115,900 input capacity")

    invalid_attrs = Map.put(attrs, "generation_max_tokens", "40000")
    render_change(view, "validate", %{"configured_agent" => invalid_attrs})

    assert has_element?(view, "#agent-token-budget", "must be at most 32768 tokens")
    assert has_element?(view, ~s(#configured_agent_generation_max_tokens[value="40000"]))

    render_submit(view, "save", %{"configured_agent" => attrs})

    assert {:ok, agent} = Zaq.Agent.get_agent_by_name("Token Budget Agent")
    assert agent.generation_max_tokens == 6_000
    assert agent.model_max_context_tokens == 128_000
  end

  test "validates reasoning budget bounds by model and persists valid Google settings", %{
    conn: conn
  } do
    install_model_catalog(TokenBudgetGoogleModels)

    credential =
      ai_credential_fixture(%{
        provider: "google",
        endpoint: "https://generativelanguage.googleapis.com/v1beta"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    attrs = %{
      "name" => "Google Reasoning Budget Agent",
      "job" => "You are a helper",
      "model" => "gemini-2.5-pro",
      "credential_id" => to_string(credential.id),
      "advanced_options_json" => "{}",
      "model_max_context_tokens" => "1048576",
      "generation_max_tokens" => "36000",
      "reasoning_budget_tokens" => "28000"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})

    assert has_element?(
             view,
             ~s(#configured_agent_reasoning_budget_tokens[value="28000"][min="128"][max="32768"])
           )

    refute has_element?(
             view,
             "#configured_agent_reasoning_budget_tokens-control",
             "is not supported for this model and provider"
           )

    flash_attrs = Map.put(attrs, "model", "gemini-2.5-flash")

    render_change(view, "validate", %{
      "_target" => ["configured_agent", "model"],
      "configured_agent" => flash_attrs
    })

    assert has_element?(
             view,
             ~s(#configured-agent-model-select input[type="hidden"][value="gemini-2.5-flash"])
           )

    assert has_element?(
             view,
             ~s(#configured_agent_reasoning_budget_tokens[value="28000"][max="24576"])
           )

    assert has_element?(view, ~s(#configured_agent_generation_max_tokens[value="36000"]))

    assert has_element?(
             view,
             "#configured_agent_reasoning_budget_tokens-control",
             "must be at most 24576 tokens for this model"
           )

    render_submit(view, "save", %{"configured_agent" => flash_attrs})

    assert has_element?(
             view,
             "#configured_agent_reasoning_budget_tokens-control",
             "must be at most 24576 tokens for this model"
           )

    assert has_element?(
             view,
             ~s(#configured_agent_reasoning_budget_tokens[value="28000"][max="24576"])
           )

    assert {:error, :agent_not_found} =
             Zaq.Agent.get_agent_by_name("Google Reasoning Budget Agent")

    render_submit(view, "save", %{"configured_agent" => attrs})

    assert render(view) =~ "Agent created"
    assert {:ok, agent} = Zaq.Agent.get_agent_by_name("Google Reasoning Budget Agent")
    assert agent.model == "gemini-2.5-pro"
    assert agent.credential_id == credential.id
    assert agent.generation_max_tokens == 36_000
    assert agent.reasoning_budget_tokens == 28_000
    assert is_nil(agent.reasoning_effort)
  end

  test "uses credential-discovered metadata for preview, save and request fitting", %{conn: conn} do
    install_model_catalog(CredentialDiscoveredModels)
    credential = ai_credential_fixture(%{provider: "openai", api_key: "test-discovery-key"})
    assert ProviderModels.model(credential.provider, "credential-only") == nil

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    attrs = %{
      "name" => "Credential-scoped budget",
      "job" => "Answer briefly",
      "credential_id" => to_string(credential.id),
      "model" => "credential-only",
      "model_max_context_tokens" => "16000",
      "generation_max_tokens" => "4096",
      "reasoning_effort" => "high"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})

    assert has_element?(
             view,
             "#configured_agent_reasoning_effort option[value='high'][selected]",
             "High"
           )

    assert has_element?(view, "#agent-token-budget-capacity", "128 input capacity")

    render_submit(view, "save", %{"configured_agent" => attrs})
    assert {:ok, agent} = Zaq.Agent.get_agent_by_name(attrs["name"])
    assert agent.reasoning_effort == "high"
    assert {:ok, runtime} = Factory.runtime_config(agent)
    assert runtime.context_window.max_input_tokens == 128

    context = AIContext.new() |> AIContext.append_user(String.duplicate("request ", 100))
    request = %{messages: AIContext.to_messages(context), llm_opts: runtime.llm_opts}

    assert {:error, {:context_window_exceeded, :mandatory_payload_too_large}} =
             RequestTransformer.transform_request(
               request,
               %{context: context},
               struct(Config, llm: %{max_tokens: agent.generation_max_tokens}),
               runtime
             )
  end

  test "typing and Reset share a query-free budget preview and retain unsaved edits", %{
    conn: conn
  } do
    credential = ai_credential_fixture(%{provider: "openai"})
    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))
    attach_repo_query_telemetry(self(), view.pid)

    attrs = %{
      "name" => "Unsaved name",
      "job" => "Unsaved job",
      "credential_id" => to_string(credential.id),
      "model" => "gpt-4.1-mini",
      "model_max_context_tokens" => "4000",
      "generation_max_tokens" => "6000",
      "enabled_mcp_endpoint_ids" => ["999999"],
      "advanced_options_json" => "{unsaved"
    }

    render_change(view, "validate", %{"configured_agent" => attrs})
    assert has_element?(view, "#agent-token-budget", "must leave room for model input")
    assert_no_budget_preview_reads()

    default = ProviderModels.model_for_credential(credential, attrs["model"]).limits.context
    manual = Map.put(attrs, "model_max_context_tokens", to_string(default))
    manual_html = render_change(view, "validate", %{"configured_agent" => manual})
    assert_no_budget_preview_reads()

    render_change(view, "validate", %{"configured_agent" => attrs})
    reset_html = render_click(element(view, "#reset-model-context-tokens"))
    assert_no_budget_preview_reads()

    assert budget_markup(manual_html) == budget_markup(reset_html)
    refute has_element?(view, "#agent-token-budget", "must leave room for model input")

    assert has_element?(
             view,
             "#configured-agent-form input[name='configured_agent[name]'][value='Unsaved name']"
           )

    assert has_element?(
             view,
             "#configured-agent-form textarea[name='configured_agent[advanced_options_json]']",
             "{unsaved"
           )

    assert has_element?(
             view,
             "#configured-agent-form input[name='configured_agent[enabled_mcp_endpoint_ids][]'][value='999999']"
           )
  end

  defp assert_no_budget_preview_reads do
    sources = drain_repo_query_sources()

    refute Enum.any?(
             sources,
             &(&1 in ["ai_provider_credentials", "connect_credentials", "mcp_endpoints"])
           )
  end

  defp budget_markup(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#agent-token-budget")
    |> LazyHTML.to_html()
  end

  test "preserves manually overridden context window during unrelated validation", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "_target" => ["configured_agent", "name"],
      "configured_agent" => %{
        "name" => "Context Agent Override",
        "description" => "",
        "job" => "You are a helper",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "model_max_context_tokens" => "120000",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    assert has_element?(
             view,
             ~s(input[name="configured_agent[model_max_context_tokens]"][value="120000"])
           )

    refute has_element?(view, "#reset-model-context-tokens[disabled]")
  end

  test "reset context window restores selected model metadata without clobbering fields", %{
    conn: conn
  } do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "_target" => ["configured_agent", "name"],
      "configured_agent" => %{
        "name" => "Unsaved Context Agent",
        "description" => "Draft description",
        "job" => "Draft job",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "model_max_context_tokens" => "120000",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    render_click(element(view, "#reset-model-context-tokens"))

    assert has_element?(
             view,
             ~s(input[name="configured_agent[model_max_context_tokens]"][value="1047576"])
           )

    assert has_element?(
             view,
             ~s(input[name="configured_agent[name]"][value="Unsaved Context Agent"])
           )

    assert render(view) =~ "Draft job"
    assert render(view) =~ "Draft description"
  end

  test "clears context window when selected model has no catalog metadata", %{conn: conn} do
    credential = ai_credential_fixture(%{provider: "custom", endpoint: "https://example.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "_target" => ["configured_agent", "model"],
      "configured_agent" => %{
        "name" => "Custom Context Agent",
        "description" => "",
        "job" => "You are a helper",
        "model" => "custom-model",
        "credential_id" => to_string(credential.id),
        "model_max_context_tokens" => "120000",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    assert has_element?(
             view,
             ~s(input[name="configured_agent[model_max_context_tokens]"][value=""])
           )

    refute has_element?(view, "#reset-model-context-tokens")
  end

  test "creates agent from form", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    agent_name = "BO Agent #{:erlang.unique_integer([:positive])}"

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => agent_name,
        "description" => "Test description",
        "job" => "You are a helper",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "max_iterations" => "2",
        "idle_time_seconds" => "900",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Agent created"
    assert render(view) =~ agent_name

    assert Enum.any?(Zaq.Agent.list_agents(), fn agent ->
             agent.name == agent_name and agent.max_iterations == 2
           end)

    refute has_element?(view, "#agent-form-drawer")
  end

  test "creates an agent from a custom endpoint credential", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "custom", endpoint: "https://example.com/v1"})

    agent_name = "Custom BO Agent #{:erlang.unique_integer([:positive])}"

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => agent_name,
        "job" => "You are a helper",
        "model" => "qwen2.5:7b",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Agent created"

    assert Enum.any?(Zaq.Agent.list_agents(), &(&1.name == agent_name))
  end

  test "does not show field validation errors on change before save", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{not-json",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    html = render(view)
    refute html =~ "advanced options must be valid JSON"
  end

  test "save with invalid advanced options json keeps form in validation state", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "Broken JSON Save",
        "description" => "",
        "job" => "You are a helper",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{broken",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_submit()

    html = render(view)
    assert html =~ "advanced options must be valid JSON"
    refute html =~ "Agent created"
  end

  test "does not show object-shape advanced options error on change before save", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "[1,2,3]",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_change()

    html = render(view)
    refute html =~ "advanced options must be a JSON object"
  end

  test "edits an existing agent", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    name = "Editable Agent #{System.unique_integer([:positive])}"

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: name,
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "#{name} Updated",
        "description" => "after",
        "job" => "You are v2",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Agent updated"
    assert render(view) =~ "#{name} Updated"
  end

  test "save with invalid advanced options json in edit mode keeps update errors visible", %{
    conn: conn
  } do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Edit Broken JSON Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => agent.name,
        "description" => "",
        "job" => "You are v2",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{broken",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_submit()

    html = render(view)
    assert html =~ "advanced options must be valid JSON"
    refute html =~ "Agent updated"
  end

  test "edit notice includes stopped runtime server count when update kills servers", %{
    conn: conn
  } do
    credential =
      ai_credential_fixture(%{
        name: "Notice Count Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    name = "Notice Count Agent #{System.unique_integer([:positive])}"

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: name,
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    server_id = "agent:mattermost:person:#{agent.id}"

    assert {:ok, _ref} =
             ServerManager.ensure_server(agent, server_id, nil,
               actor: %{kind: :system, subject: "agents-live-test"}
             )

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "#{name} Updated",
        "description" => "after",
        "job" => "You are v2",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "idle_time_seconds" => "900",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~
             "Agent updated. 1 runtime server stopped; it will restart on next message."

    assert render(view) =~ "#{name} Updated"
  end

  test "edit notice pluralizes stopped runtime server count", %{conn: conn} do
    {:ok, person} = People.create_person(%{full_name: "Plural Notice Person"})

    credential =
      ai_credential_fixture(%{
        name: "Plural Notice Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1",
        api_key: "x"
      })

    name = "Plural Notice Agent #{System.unique_integer([:positive])}"

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: name,
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _ref} =
             ServerManager.ensure_server(agent, "agent:mattermost:person:#{person.id}", nil,
               actor: %{person: %{id: person.id}}
             )

    assert {:ok, _ref} =
             ServerManager.ensure_server(agent, "agent:slack:person:#{person.id}", nil,
               actor: %{person: %{id: person.id}}
             )

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => "#{name} Updated",
        "description" => "after",
        "job" => "You are v2",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "idle_time_seconds" => "900",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~
             "Agent updated. 2 runtime servers stopped; they will restart on next message."
  end

  test "edit shows MCP warnings when runtime sync returns warnings", %{conn: conn} do
    {:ok, person} = People.create_person(%{full_name: "Warning Runtime Person"})

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Warning Agent #{System.unique_integer([:positive])}",
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    assert {:ok, _ref} =
             ServerManager.ensure_server(agent, "agent:mattermost:person:#{person.id}", nil,
               actor: %{person: %{id: person.id}}
             )

    previous_runtime_sync_module = Application.get_env(:zaq, :agent_runtime_sync_module)

    on_exit(fn ->
      case previous_runtime_sync_module do
        nil -> Application.delete_env(:zaq, :agent_runtime_sync_module)
        module -> Application.put_env(:zaq, :agent_runtime_sync_module, module)
      end
    end)

    Application.put_env(:zaq, :agent_runtime_sync_module, WarningRuntimeSync)

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#agent-row-#{agent.id}"))

    html =
      view
      |> form("#configured-agent-form",
        configured_agent: %{
          "name" => agent.name,
          "description" => "after",
          "job" => "You are v2",
          "model" => "gpt-4.1-mini",
          "credential_id" => to_string(credential.id),
          "strategy" => "react",
          "enabled_tool_keys" => [""],
          "advanced_options_json" => "{}",
          "conversation_enabled" => "false",
          "active" => "true"
        }
      )
      |> render_submit()

    state = :sys.get_state(view.pid)
    warning = Phoenix.Flash.get(state.socket.assigns.flash, :warning)

    assert html =~ "Agent updated"
    assert warning =~ "Agent saved with MCP warnings:"
    assert warning =~ "endpoint_id"
    assert warning =~ ":boom"
  end

  test "save fails for duplicate name on create and update", %{conn: conn} do
    credential =
      ai_credential_fixture(%{
        name: "Duplicate Name Credential #{System.unique_integer([:positive, :monotonic])}",
        provider: "openai",
        endpoint: "https://api.openai.com/v1"
      })

    existing_name = "Duplicate Agent #{System.unique_integer([:positive])}"

    {:ok, existing} =
      Zaq.Agent.create_agent(%{
        name: existing_name,
        description: "",
        job: "existing",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, to_update} =
      Zaq.Agent.create_agent(%{
        name: "Updatable Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "update",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => existing_name,
        "description" => "",
        "job" => "new",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "has already been taken"
    assert has_element?(view, "#configured-agent-form")
    refute render(view) =~ "Agent updated"

    view
    |> element("#agent-row-#{to_update.id}")
    |> render_click()

    view
    |> form("#configured-agent-form",
      configured_agent: %{
        "name" => existing.name,
        "description" => "",
        "job" => "changed",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "has already been taken"
    assert has_element?(view, "#configured-agent-form")
    assert render(view) =~ to_update.name
    refute render(view) =~ "Agent updated"
  end

  test "validation accepts empty advanced options and non-list tool keys", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    html =
      render_change(view, "validate", %{
        "configured_agent" => %{
          "name" => "Inline Tool Key",
          "description" => "",
          "job" => "Job",
          "model" => "gpt-4.1-mini",
          "credential_id" => to_string(credential.id),
          "strategy" => "react",
          "enabled_tool_keys" => "basic.sleep",
          "advanced_options_json" => "",
          "conversation_enabled" => "false",
          "active" => "true"
        }
      })

    refute html =~ "advanced options must be valid JSON"
  end

  test "validation accepts scalar MCP endpoint and skill ids", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Scalar MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    skill = create_skill!(%{name: "scalar-id-skill"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    html =
      render_change(view, "validate", %{
        "configured_agent" => %{
          "name" => "Scalar IDs",
          "description" => "",
          "job" => "Job",
          "model" => "gpt-4.1-mini",
          "credential_id" => to_string(credential.id),
          "strategy" => "react",
          "enabled_tool_keys" => [""],
          "enabled_mcp_endpoint_ids" => to_string(endpoint.id),
          "enabled_skill_ids" => to_string(skill.id),
          "advanced_options_json" => "{}",
          "conversation_enabled" => "false",
          "active" => "true"
        }
      })

    assert html =~ "Scalar IDs"
    assert has_element?(view, ~s([data-selected-mcp-endpoint-id="#{endpoint.id}"]))
    assert has_element?(view, "[data-selected-skill-id='#{skill.id}']")
  end

  test "validation with invalid credential ids keeps model options empty", %{conn: conn} do
    ai_credential_fixture(%{
      provider: "provider_not_found_zaq",
      endpoint: "https://example.com/v1"
    })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "credential_id" => "abc",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    refute has_element?(view, "#configured-agent-model-select")

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "credential_id" => "999999999",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    refute has_element?(view, "#configured-agent-model-select")
  end

  test "validation keeps model options empty for missing and blank credential ids", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    refute has_element?(view, "#configured-agent-model-select")

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "credential_id" => "",
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    refute has_element?(view, "#configured-agent-model-select")
  end

  test "validation handles provider ids unknown to existing atoms", %{conn: conn} do
    unknown_provider_credential =
      ai_credential_fixture(%{
        provider: "provider_not_found_zaq",
        endpoint: "https://example.com/v1"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => "",
        "description" => "",
        "job" => "",
        "model" => "",
        "credential_id" => to_string(unknown_provider_credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    refute has_element?(view, "#configured-agent-model-select")
  end

  test "validation accepts unsupported tool-key shape as empty selection", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    html =
      render_change(view, "validate", %{
        "configured_agent" => %{
          "name" => "Tool Shape",
          "description" => "",
          "job" => "Job",
          "model" => "gpt-4.1-mini",
          "credential_id" => to_string(credential.id),
          "strategy" => "react",
          "enabled_tool_keys" => 123,
          "advanced_options_json" => "{}",
          "conversation_enabled" => "false",
          "active" => "true"
        }
      })

    assert html =~ "Tool Shape"
  end

  test "selecting an already-listed row does not re-query configured_agents", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "No Requery Row #{System.unique_integer([:positive])}",
        description: "",
        job: "row",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    attach_repo_query_telemetry(self())

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    _ = drain_repo_query_sources()

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    sources = drain_repo_query_sources()
    refute Enum.any?(sources, &(&1 == "configured_agents"))
  end

  test "edit-mode validate does not re-query credential or selected agent", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "No Requery Validate #{System.unique_integer([:positive])}",
        description: "existing",
        job: "job",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    attach_repo_query_telemetry(self())

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    _ = drain_repo_query_sources()

    render_change(view, "validate", %{
      "configured_agent" => %{
        "name" => agent.name,
        "description" => "updated",
        "job" => agent.job,
        "model" => agent.model,
        "credential_id" => to_string(agent.credential_id),
        "strategy" => agent.strategy,
        "enabled_tool_keys" => [],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }
    })

    sources = drain_repo_query_sources()
    refute Enum.any?(sources, &(&1 == "ai_provider_credentials"))
    refute Enum.any?(sources, &(&1 == "configured_agents"))
  end

  test "validate handles non-binary advanced options payloads in raw event calls without surfacing error" do
    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    socket = stubbed_raw_socket(socket)

    {:noreply, socket} =
      AgentsLive.handle_event(
        "validate",
        %{
          "configured_agent" => %{
            "name" => "Raw Payload",
            "description" => "",
            "job" => "",
            "model" => "",
            "strategy" => "react",
            "enabled_tool_keys" => 123,
            "advanced_options_json" => %{},
            "conversation_enabled" => "false",
            "active" => "true"
          }
        },
        socket
      )

    assert socket.assigns.advanced_options_error == nil
    assert Changeset.get_field(socket.assigns.changeset, :enabled_tool_keys) == []
  end

  test "raw validate ignores malformed MCP endpoint and skill id payloads" do
    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      AgentsLive.handle_event(
        "new_agent",
        %{},
        socket
      )

    {:noreply, socket} =
      AgentsLive.handle_event(
        "validate",
        %{
          "configured_agent" => %{
            "name" => "Malformed IDs",
            "description" => "",
            "job" => "Job",
            "model" => "",
            "strategy" => "react",
            "enabled_tool_keys" => [],
            "enabled_mcp_endpoint_ids" => %{},
            "enabled_skill_ids" => %{},
            "advanced_options_json" => "{}",
            "conversation_enabled" => "false",
            "active" => "true"
          }
        },
        socket
      )

    assert Changeset.get_field(socket.assigns.changeset, :enabled_mcp_endpoint_ids) == []
    assert Changeset.get_field(socket.assigns.changeset, :enabled_skill_ids) == []
  end

  test "raw validate normalizes integer MCP endpoint and skill ids" do
    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Raw Integer MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    skill = create_skill!(%{name: "raw-integer-skill"})

    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      AgentsLive.handle_event(
        "new_agent",
        %{},
        socket
      )

    {:noreply, socket} =
      AgentsLive.handle_event(
        "validate",
        %{
          "configured_agent" => %{
            "name" => "Integer IDs",
            "description" => "",
            "job" => "Job",
            "model" => "",
            "strategy" => "react",
            "enabled_tool_keys" => [],
            "enabled_mcp_endpoint_ids" => endpoint.id,
            "enabled_skill_ids" => skill.id,
            "advanced_options_json" => "{}",
            "conversation_enabled" => "false",
            "active" => "true"
          }
        },
        socket
      )

    assert Changeset.get_field(socket.assigns.changeset, :enabled_mcp_endpoint_ids) == [
             endpoint.id
           ]

    assert Changeset.get_field(socket.assigns.changeset, :enabled_skill_ids) == [skill.id]
  end

  test "raw select renders non-map advanced options as empty json" do
    agent = %ConfiguredAgent{
      id: 987_654,
      name: "Raw Non Map Options",
      description: "",
      job: "Job",
      model: "gpt-4.1-mini",
      strategy: "react",
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [],
      enabled_skill_ids: [],
      advanced_options: "not-a-map",
      conversation_enabled: false,
      active: true
    }

    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    socket = Phoenix.Component.assign(socket, agents: [agent])

    {:noreply, socket} =
      AgentsLive.handle_event("select_agent", %{"id" => to_string(agent.id)}, socket)

    assert socket.assigns.selected_agent.id == agent.id
    assert socket.assigns.advanced_options_json == "{}"
  end

  test "raw select falls back to empty json when advanced options cannot be encoded" do
    agent = %ConfiguredAgent{
      id: 987_655,
      name: "Raw Encode Fallback",
      description: "",
      job: "Job",
      model: "gpt-4.1-mini",
      strategy: "react",
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [],
      enabled_skill_ids: [],
      advanced_options: %{"bad" => <<255>>},
      conversation_enabled: false,
      active: true
    }

    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    socket = Phoenix.Component.assign(socket, agents: [agent])

    {:noreply, socket} =
      AgentsLive.handle_event("select_agent", %{"id" => to_string(agent.id)}, socket)

    assert socket.assigns.advanced_options_json == "{}"
  end

  test "raw edit validate fetches selected agent when only selected id is assigned" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Raw Fallback Agent #{System.unique_integer([:positive])}",
        description: "before",
        job: "before",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    socket =
      Phoenix.Component.assign(socket,
        mode: :edit,
        selected_agent_id: agent.id,
        selected_agent: nil
      )

    {:noreply, socket} =
      AgentsLive.handle_event(
        "validate",
        %{
          "configured_agent" => %{
            "name" => agent.name,
            "description" => "after",
            "job" => "after",
            "model" => agent.model,
            "credential_id" => to_string(agent.credential_id),
            "strategy" => agent.strategy,
            "enabled_tool_keys" => [],
            "advanced_options_json" => "{}",
            "conversation_enabled" => "false",
            "active" => "true"
          }
        },
        socket
      )

    assert socket.assigns.changeset.data.id == agent.id
    assert Changeset.get_change(socket.assigns.changeset, :description) == "after"
  end

  test "delete_agent falls back when changeset has no base error" do
    with_agents_live_router_response(
      {:error, %ConfiguredAgent{} |> Changeset.change() |> Changeset.add_error(:name, "bad")},
      fn ->
        {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
        socket = stubbed_raw_socket(socket)

        {:noreply, socket} = AgentsLive.handle_event("delete_agent", %{"id" => "123"}, socket)

        assert Phoenix.Flash.get(socket.assigns.flash, :error) =~ "Failed to delete agent"
      end
    )
  end

  test "delete_agent handles unexpected dispatch response" do
    with_agents_live_router_response(:unexpected_delete_response, fn ->
      {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = stubbed_raw_socket(socket)

      {:noreply, socket} = AgentsLive.handle_event("delete_agent", %{"id" => "123"}, socket)

      assert Phoenix.Flash.get(socket.assigns.flash, :error) =~
               "Failed to delete agent: :unexpected_delete_response"
    end)
  end

  test "create agent handles wrapped payload response with no warnings" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    agent = %ConfiguredAgent{
      id: 987_001,
      name: "Runtime Payload Agent",
      credential_id: credential.id,
      model: "gpt-4.1-mini",
      strategy: "react",
      enabled_tool_keys: [],
      enabled_mcp_endpoint_ids: [],
      enabled_skill_ids: [],
      advanced_options: %{"temperature" => 0.2},
      conversation_enabled: false,
      active: true
    }

    with_agents_live_router_response({:ok, %{agent: agent}}, fn ->
      {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = stubbed_raw_socket(socket)
      {:noreply, socket} = AgentsLive.handle_event("new_agent", %{}, socket)

      valid_attrs = %{
        "name" => agent.name,
        "description" => "",
        "job" => "You are a helper",
        "model" => agent.model,
        "credential_id" => to_string(credential.id),
        "strategy" => agent.strategy,
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{\"temperature\":0.2}",
        "conversation_enabled" => "false",
        "active" => "true"
      }

      {:noreply, socket} =
        AgentsLive.handle_event("save", %{"configured_agent" => valid_attrs}, socket)

      assert socket.assigns.mode == :idle
      assert socket.assigns.selected_agent_id == nil
      assert socket.assigns.selected_agent == nil
      assert Phoenix.Flash.get(socket.assigns.flash, :info) =~ "Agent created"
    end)
  end

  test "create agent shows generic error on dispatch failure" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    with_agents_live_router_response({:error, :create_failed}, fn ->
      {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = stubbed_raw_socket(socket)
      {:noreply, socket} = AgentsLive.handle_event("new_agent", %{}, socket)

      valid_attrs = %{
        "name" => "Create Failure Agent",
        "description" => "",
        "job" => "You are a helper",
        "model" => "gpt-4.1-mini",
        "credential_id" => to_string(credential.id),
        "strategy" => "react",
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }

      {:noreply, socket} =
        AgentsLive.handle_event("save", %{"configured_agent" => valid_attrs}, socket)

      assert Phoenix.Flash.get(socket.assigns.flash, :error) =~
               "Failed to create agent: :create_failed"

      assert socket.assigns.form_notice == nil
    end)
  end

  test "update agent assigns changeset on validation error" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Update Validation Agent #{System.unique_integer([:positive])}",
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    changeset = Zaq.Agent.change_agent(agent, %{name: ""})

    with_agents_live_router_response({:error, changeset}, fn ->
      {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = stubbed_raw_socket(socket)

      socket =
        Phoenix.Component.assign(socket,
          mode: :edit,
          selected_agent: agent,
          selected_agent_id: agent.id
        )

      valid_attrs = %{
        "name" => agent.name,
        "description" => "after",
        "job" => "You are v2",
        "model" => agent.model,
        "credential_id" => to_string(credential.id),
        "strategy" => agent.strategy,
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }

      {:noreply, socket} =
        AgentsLive.handle_event("save", %{"configured_agent" => valid_attrs}, socket)

      assert socket.assigns.changeset.action == :update
      assert socket.assigns.form_notice == nil
      assert Phoenix.Flash.get(socket.assigns.flash, :info) == nil
    end)
  end

  test "update notice treats non-list stopped ids as zero" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Update Stop Count Agent #{System.unique_integer([:positive])}",
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    with_agents_live_router_response(
      {:ok, %{agent: agent, runtime: %{"stopped_server_ids" => "not-list"}}},
      fn ->
        {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
        socket = stubbed_raw_socket(socket)

        socket =
          Phoenix.Component.assign(socket,
            mode: :edit,
            selected_agent: agent,
            selected_agent_id: agent.id
          )

        valid_attrs = %{
          "name" => agent.name,
          "description" => "after",
          "job" => "You are v2",
          "model" => agent.model,
          "credential_id" => to_string(credential.id),
          "strategy" => agent.strategy,
          "enabled_tool_keys" => [""],
          "advanced_options_json" => "{}",
          "conversation_enabled" => "false",
          "active" => "true"
        }

        {:noreply, socket} =
          AgentsLive.handle_event("save", %{"configured_agent" => valid_attrs}, socket)

        assert socket.assigns.form_notice == "Agent updated"
      end
    )
  end

  test "update warning handles malformed runtime payload" do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Update Warning Agent #{System.unique_integer([:positive])}",
        description: "before",
        job: "You are v1",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    with_agents_live_router_response({:ok, %{agent: agent, runtime: :bad_runtime}}, fn ->
      {:ok, socket} = AgentsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
      socket = stubbed_raw_socket(socket)

      socket =
        Phoenix.Component.assign(socket,
          mode: :edit,
          selected_agent: agent,
          selected_agent_id: agent.id
        )

      valid_attrs = %{
        "name" => agent.name,
        "description" => "after",
        "job" => "You are v2",
        "model" => agent.model,
        "credential_id" => to_string(credential.id),
        "strategy" => agent.strategy,
        "enabled_tool_keys" => [""],
        "advanced_options_json" => "{}",
        "conversation_enabled" => "false",
        "active" => "true"
      }

      {:noreply, socket} =
        AgentsLive.handle_event("save", %{"configured_agent" => valid_attrs}, socket)

      assert socket.assigns.form_notice == "Agent updated"
      assert Phoenix.Flash.get(socket.assigns.flash, :warning) == nil
    end)
  end

  test "tools modal lists enabled tools and allows removing from modal", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Modal Tool Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "tool modal",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: ["basic.sleep"],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    view
    |> element("#agent-row-#{agent.id}")
    |> render_click()

    render_click(element(view, "#add-tools-button"))

    html = render(view)
    assert html =~ "Enabled tools"
    assert html =~ "Sleep"

    view
    |> element("#agent-tools-picker-modal button[phx-click=\"remove_tool\"]")
    |> render_click()

    refute has_element?(view, ~s([data-selected-tool-key="basic.sleep"]))
  end

  test "adds a tool from picker and dedupes repeated selections", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    render_change(view, "add_tool_from_picker", %{"tool_key" => "basic.sleep"})
    render_change(view, "add_tool_from_picker", %{"tool_key" => "basic.sleep"})

    html = render(view)
    assert has_element?(view, ~s([data-selected-tool-key="basic.sleep"]))
    assert html |> String.split(~s(data-selected-tool-key="basic.sleep")) |> length() == 2
  end

  test "picker open/close and empty add events are no-ops", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Picker MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#new-agent-button"))

    render_click(element(view, "#add-tools-button"))
    assert has_element?(view, "#agent-tools-picker-modal")

    render_click(
      element(view, "#agent-tools-picker-modal button[phx-click='close_tools_picker']")
    )

    refute has_element?(view, "#agent-tools-picker-modal")

    render_change(view, "add_tool_from_picker", %{"tool_key" => ""})
    refute has_element?(view, "[data-selected-tool-key]")

    render_click(element(view, "#add-mcp-button"))
    assert has_element?(view, "#agent-mcp-picker-modal")

    render_click(element(view, "#agent-mcp-picker-modal button[phx-click='close_mcp_picker']"))
    refute has_element?(view, "#agent-mcp-picker-modal")

    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => ""})
    refute has_element?(view, "[data-selected-mcp-endpoint-id]")

    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => to_string(endpoint.id)})
    assert has_element?(view, ~s([data-selected-mcp-endpoint-id="#{endpoint.id}"]))
  end

  test "toggle_form_boolean updates conversation and active values", %{conn: conn} do
    _credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#new-agent-button"))

    before = render(view)

    render_click(
      element(
        view,
        "button[phx-click='toggle_form_boolean'][phx-value-field='conversation_enabled']"
      )
    )

    render_click(
      element(view, "button[phx-click='toggle_form_boolean'][phx-value-field='active']")
    )

    after_html = render(view)

    refute before == after_html
  end

  test "select_agent falls back to fetching an agent created after mount", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Late Created Agent #{System.unique_integer([:positive])}",
        description: "late",
        job: "late job",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    html = render_click(view, "select_agent", %{"id" => to_string(agent.id)})

    assert html =~ agent.name
    assert has_element?(view, "#configured-agent-form")
  end

  test "deleting selected agent closes the form", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Selected Delete Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "delete selected",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#agent-row-#{agent.id}"))

    html = render_click(element(view, "#delete-agent-button"))

    assert html =~ "Agent deleted"
    refute has_element?(view, "#configured-agent-form")
    refute Enum.any?(Zaq.Agent.list_agents(), &(&1.id == agent.id))
  end

  test "deleting in-use agent shows base changeset error", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, agent} =
      Zaq.Agent.create_agent(%{
        name: "Delete In Use Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "delete in use",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: true,
        active: true,
        advanced_options: %{}
      })

    previous_default_agent_id = ZaqSystem.get_global_default_agent_id()
    :ok = ZaqSystem.set_global_default_agent_id(nil)
    :ok = ZaqSystem.set_global_default_agent_id(agent.id)

    on_exit(fn -> ZaqSystem.set_global_default_agent_id(previous_default_agent_id) end)

    {:ok, view, _html} = live(conn, ~p"/bo/agents")

    render_click(element(view, "#agent-row-#{agent.id}"))

    html = render_click(element(view, "#delete-agent-button"))

    assert html =~ "Agent is in use by:"
    assert html =~ "incoming routing global default"
    assert Enum.any?(Zaq.Agent.list_agents(), &(&1.id == agent.id))
    assert has_element?(view, "#configured-agent-form")
  end

  test "deleting another agent leaves the current edit form open", %{conn: conn} do
    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

    {:ok, selected} =
      Zaq.Agent.create_agent(%{
        name: "Selected Keep Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "keep selected",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, other} =
      Zaq.Agent.create_agent(%{
        name: "Other Delete Agent #{System.unique_integer([:positive])}",
        description: "",
        job: "delete other",
        model: "gpt-4.1-mini",
        credential_id: credential.id,
        strategy: "react",
        enabled_tool_keys: [],
        conversation_enabled: false,
        active: true,
        advanced_options: %{}
      })

    {:ok, view, _html} = live(conn, ~p"/bo/agents")
    render_click(element(view, "#agent-row-#{selected.id}"))

    html = render_click(view, "delete_agent", %{"id" => to_string(other.id)})

    assert html =~ "Agent deleted"
    assert html =~ selected.name
    assert has_element?(view, "#configured-agent-form")
    refute Enum.any?(Zaq.Agent.list_agents(), &(&1.id == other.id))
  end

  describe "skills picker" do
    defp create_skill!(attrs) do
      {:ok, skill} =
        %{
          body: "Instructions.",
          description: "What this skill does, and when to use it.",
          provided_tool_keys: [],
          tags: []
        }
        |> Map.merge(attrs)
        |> Skills.create_skill()

      skill
    end

    test "attaches a skill via the picker and persists it on save", %{conn: conn} do
      credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      skill = create_skill!(%{name: "picker-skill", tags: ["math"]})
      agent_name = "Skill Picker Agent #{:erlang.unique_integer([:positive])}"

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#new-agent-button"))

      render_click(element(view, "#add-skills-button"))
      assert has_element?(view, "#agent-skills-picker-modal")

      render_change(view, "add_skill_from_picker", %{"skill_id" => to_string(skill.id)})

      assert has_element?(view, "[data-selected-skill-id='#{skill.id}']")

      view
      |> form("#configured-agent-form",
        configured_agent: %{
          "name" => agent_name,
          "description" => "",
          "job" => "You are a helper",
          "model" => "gpt-4.1-mini",
          "credential_id" => to_string(credential.id),
          "strategy" => "react",
          "enabled_tool_keys" => [""],
          "advanced_options_json" => "{}",
          "active" => "true"
        }
      )
      |> render_submit()

      assert render(view) =~ "Agent created"

      created = Enum.find(Zaq.Agent.list_agents(), &(&1.name == agent_name))
      assert created.enabled_skill_ids == [skill.id]
    end

    test "removes an attached skill", %{conn: conn} do
      credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      skill = create_skill!(%{name: "removable-skill"})

      {:ok, agent} =
        Zaq.Agent.create_agent(%{
          name: "Skill Remove Agent #{:erlang.unique_integer([:positive])}",
          job: "test",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_skill_ids: [skill.id]
        })

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#agent-row-#{agent.id}"))

      assert has_element?(view, "[data-selected-skill-id='#{skill.id}']")

      view
      |> element("[data-selected-skill-id='#{skill.id}'] button[phx-click=remove_skill]")
      |> render_click()

      refute has_element?(view, "[data-selected-skill-id='#{skill.id}']")
    end

    test "shows ghost warning for a deleted skill still referenced by the agent", %{conn: conn} do
      credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      skill = create_skill!(%{name: "ghosted-skill"})

      {:ok, agent} =
        Zaq.Agent.create_agent(%{
          name: "Skill Ghost Agent #{:erlang.unique_integer([:positive])}",
          job: "test",
          model: "gpt-4.1-mini",
          credential_id: credential.id,
          strategy: "react",
          enabled_skill_ids: [skill.id]
        })

      {:ok, _} = Skills.delete_skill(skill)

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#agent-row-#{agent.id}"))

      html = render(view)
      assert html =~ "Unknown skill ##{skill.id}"
      assert html =~ "Removed"
    end

    test "picker offers only active unattached skills, searchable by tag", %{conn: conn} do
      _credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      create_skill!(%{name: "taggy-skill", tags: ["finance"]})
      create_skill!(%{name: "inactive-skill", active: false})

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#new-agent-button"))
      render_click(element(view, "#add-skills-button"))

      html = render(view)
      assert html =~ "taggy-skill (finance)"
      refute html =~ "inactive-skill"
    end

    test "picker close and blank selection leave skills unchanged", %{conn: conn} do
      _credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      create_skill!(%{name: "blank-picker-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#new-agent-button"))

      render_click(element(view, "#add-skills-button"))
      assert has_element?(view, "#agent-skills-picker-modal")

      view
      |> element("#agent-skills-picker-modal button[phx-click='close_skills_picker']")
      |> render_click()

      refute has_element?(view, "#agent-skills-picker-modal")

      render_change(view, "add_skill_from_picker", %{"skill_id" => ""})

      assert render(view) =~ "No skills attached."
    end

    test "invalid skill picker id is ignored", %{conn: conn} do
      _credential =
        ai_credential_fixture(%{provider: "openai", endpoint: "https://api.openai.com/v1"})

      create_skill!(%{name: "invalid-picker-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/agents")
      render_click(element(view, "#new-agent-button"))

      render_change(view, "add_skill_from_picker", %{"skill_id" => "not-an-id"})

      assert render(view) =~ "No skills attached."
    end
  end

  defp attach_repo_query_telemetry(test_pid, query_pid \\ self()) do
    ref = make_ref()
    handler_id = {__MODULE__, :repo_query, ref}

    :ok =
      :telemetry.attach(
        handler_id,
        [:zaq, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == query_pid, do: send(test_pid, {:repo_query, metadata[:source]})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp drain_repo_query_sources(acc \\ []) do
    receive do
      {:repo_query, source} -> drain_repo_query_sources([source | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
