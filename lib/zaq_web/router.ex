# lib/zaq_web/router.ex

defmodule ZaqWeb.Router do
  use ZaqWeb, :router

  import JidoStudio.Router
  import WebWidget.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash

    plug ZaqWeb.Plugs.AssignConfig,
      assign: :figma_capture_enabled,
      config: {:zaq, :figma_capture_enabled, false}

    plug :put_root_layout, html: {ZaqWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :bo_auth do
    plug ZaqWeb.Plugs.Auth
  end

  pipeline :studio_enabled do
    plug ZaqWeb.Plugs.StudioGuard
  end

  pipeline :person_auth do
    plug ZaqWeb.Plugs.PersonAuth
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :bo_node_only do
    plug ZaqWeb.Plugs.RequireAnyRole, roles: [:bo]
  end

  pipeline :channels_node_only do
    plug ZaqWeb.Plugs.RequireAnyRole, roles: [:channels]
  end

  pipeline :api_stream do
    plug :fetch_query_params
  end

  # The package installs its own session/CSRF pipeline; never fetch the BO session here.
  scope "/" do
    pipe_through :channels_node_only
    web_widget("/widget", scope: "/channels")
  end

  scope "/" do
    pipe_through [:api, :channels_node_only]
    web_widget_api("/widget-api", scope: "/channels")
  end

  scope "/", ZaqWeb do
    pipe_through :browser

    get "/", PageController, :home
    get "/auth/callback", ChannelsController, :openai_oauth_callback
    live "/s/:token", Live.SharedConversationLive
  end

  scope "/people", ZaqWeb do
    pipe_through [:browser, :channels_node_only]

    post "/challenge", PersonSessionController, :request
    post "/session", PersonSessionController, :create
    delete "/session", PersonSessionController, :delete

    live_session :people_login, on_mount: {ZaqWeb.Live.People.AuthHook, :public} do
      live "/login", Live.People.LoginLive
    end
  end

  scope "/people", ZaqWeb do
    pipe_through [:browser, :channels_node_only, :person_auth]

    get "/conversations/:id/messages/:message_id/artifacts/:artifact_id",
        PersonConversationResourceController,
        :show

    get "/conversations/:id/messages/:message_id/source",
        PersonConversationResourceController,
        :show

    live_session :people, on_mount: {ZaqWeb.Live.People.AuthHook, :default} do
      live "/profile", Live.People.ProfileLive
      live "/credentials", Live.People.CredentialsLive
      live "/history", Live.People.HistoryLive
      live "/conversations/:id", Live.People.ConversationDetailLive
    end
  end

  # BO - Public
  scope "/bo", ZaqWeb do
    pipe_through [:browser, :bo_node_only]

    live "/login", Live.BO.LoginLive
    get "/bootstrap-login", BOSessionController, :bootstrap_login
    post "/bootstrap-session", BOSessionController, :complete_bootstrap
    get "/connect", PortalConnectController, :new
    post "/connect", PortalConnectController, :create
    live "/forgot-password", Live.BO.System.ForgotPasswordLive
    live "/reset-password/:token", Live.BO.System.ResetPasswordLive
    post "/session", BOSessionController, :create
    delete "/session", BOSessionController, :delete
  end

  # BO - Protected
  scope "/bo", ZaqWeb do
    pipe_through [:browser, :bo_node_only, :bo_auth]

    # File serving — raw content with correct Content-Type (opens in browser tab)
    get "/files/ref/:token", FileController, :show_ref
    get "/files/*path", FileController, :show
    get "/trace-artifacts/:id", MessageTraceArtifactController, :show
    get "/gateway-enrollment/:operation_id/request", GatewayEnrollmentFileController, :show

    live_session :bo, on_mount: {ZaqWeb.Live.BO.AuthHook, :default} do
      live "/connect/status/:job_id", Live.BO.System.PortalConnectStatusLive
      live "/dashboard", Live.BO.DashboardLive
      live "/dashboard/llm-performance", Live.BO.LLMPerformanceLive
      live "/dashboard/conversations-metrics", Live.BO.ConversationsMetricsLive
      live "/dashboard/knowledge-base-metrics", Live.BO.KnowledgeBaseMetricsLive
      live "/change-password", Live.BO.System.ChangePasswordLive
      live "/users", Live.BO.Accounts.UsersLive
      live "/users/new", Live.BO.Accounts.UserFormLive, :new
      live "/users/:id/edit", Live.BO.Accounts.UserFormLive, :edit
      live "/profile", Live.BO.Accounts.ProfileLive
      live "/roles", Live.BO.Accounts.RolesLive
      live "/roles/new", Live.BO.Accounts.RoleFormLive, :new
      live "/roles/:id/edit", Live.BO.Accounts.RoleFormLive, :edit
      live "/addons", Live.BO.System.AddonsLive
      live "/system-config", Live.BO.System.SystemConfigLive
      live "/gateway-enrollment", Live.BO.System.GatewayEnrollmentLive
      live "/ai-diagnostics", Live.BO.AI.AIDiagnosticsLive
      live "/prompt-templates", Live.BO.AI.PromptTemplatesLive
      live "/agents", Live.BO.AI.AgentsLive
      live "/triggers", Live.BO.AI.TriggersLive, :index
      live "/skills", Live.BO.AI.SkillsLive
      live "/ingestion", Live.BO.AI.IngestionLive
      live "/ingestion/:provider", Live.BO.AI.IngestionLive
      live "/ontology", Live.BO.AI.OntologyLive
      live "/knowledge-gap", Live.BO.AI.KnowledgeGapLive

      # Channels — index (landing page with both sections)
      live "/channels", Live.BO.Communication.ChannelsIndexLive, :index

      # Persisted communication-channel history (BO super-admin reads via Engine)
      live "/channels/history", Live.BO.Communication.ChannelHistoryLive, :index
      live "/channels/history/:id", Live.BO.Communication.ChannelHistoryLive, :show

      # Email channel configuration
      live "/channels/retrieval/email", Live.BO.Communication.NotificationEmailLive, :index
      live "/channels/retrieval/email/smtp", Live.BO.Communication.NotificationSmtpLive, :index
      live "/channels/retrieval/email/imap", Live.BO.Communication.NotificationImapLive, :index

      # Retrieval channels — provider detail pages
      live "/channels/retrieval/web_widget", Live.BO.Communication.WebWidgetLive, :index
      live "/channels/retrieval", Live.BO.Communication.ChannelsIndexLive, :retrieval
      live "/channels/retrieval/:provider", Live.BO.Communication.ChannelsLive, :retrieval

      # Data Source channels — provider detail pages
      live "/channels/data_source", Live.BO.Communication.ChannelsIndexLive, :data_source
      live "/channels/data_source/:provider", Live.BO.DataSources.ProviderLive, :show

      live "/channels/notifications/logs", Live.BO.Communication.NotificationLogsLive

      # File preview — renders MD, plain text, images in-browser
      live "/preview/*path", Live.BO.AI.FilePreviewLive

      live "/chat", Live.BO.Communication.ChatLive
      live "/history", Live.BO.Communication.HistoryLive, :index
      live "/history/archived", Live.BO.Communication.HistoryLive, :archived

      live "/conversations/:id", Live.BO.Communication.ConversationDetailLive, :show

      live "/people", Live.BO.System.PeopleLive
    end

    live_session :bo_workflows,
      on_mount: [
        {ZaqWeb.Live.BO.AuthHook, :default},
        {ZaqWeb.Live.BO.WorkflowGuard, :require_workflows}
      ] do
      live "/workflows", Live.BO.AI.WorkflowsLive, :index
      live "/workflows/:id", Live.BO.AI.WorkflowDetailLive, :show
      live "/workflows/:id/runs/:run_id", Live.BO.AI.WorkflowRunLive, :show
    end
  end

  scope "/bo", ZaqWeb do
    pipe_through [:browser, :bo_node_only, :bo_auth, :studio_enabled]

    jido_studio("/studio",
      on_mount: [
        {ZaqWeb.Live.BO.AuthHook, :default},
        {ZaqWeb.Live.BO.StudioGuard, :require_running}
      ]
    )
  end

  scope "/channels", ZaqWeb do
    pipe_through [:api, :channels_node_only]

    get "/health", ChannelsController, :health
    get "/oauth2/:provider/redirect", ChannelsController, :oauth2_redirect
    post "/webhook/:type/:provider", ChannelsController, :webhook
    post "/webhook/:type/:provider/:config_id", ChannelsController, :webhook
  end

  if Application.compile_env(:zaq, :e2e_routes, false) do
    scope "/e2e", ZaqWeb do
      pipe_through [:browser, :bo_node_only, :bo_auth]

      post "/ai-credentials", E2EController, :create_ai_credential
    end

    scope "/e2e", ZaqWeb do
      pipe_through :api

      get "/processor/fail", E2EController, :fail
      get "/processor/reset", E2EController, :reset
      get "/llm/pending", E2EController, :llm_pending
      post "/llm/release", E2EController, :llm_release

      # Describe-level teardown and filesystem helpers. Documented in
      # docs/exec-plans/active/2026-04-20-fix-e2e-flakiness.md.
      post "/reset", E2EController, :reset_all
      post "/telemetry/llm-performance", E2EController, :seed_llm_performance
      post "/addon-package", E2EController, :seed_addon_package
      post "/system-config", E2EController, :set_system_config
      post "/mcp-endpoints", E2EController, :create_mcp_endpoint
      post "/agents", E2EController, :create_agent
      post "/conversations", E2EController, :create_conversation
      post "/channel-history", E2EController, :seed_channel_history
      post "/prompt-template-defaults", E2EController, :seed_prompt_template_defaults
      post "/prompt-template-defaults/publish", E2EController, :publish_prompt_template_defaults
      post "/people-connectors", E2EController, :seed_people_connectors
      post "/ingestion/touch_file", E2EController, :touch_file
      post "/ingestion/write_file", E2EController, :write_file
      post "/ingestion/multilingual_summary", E2EController, :multilingual_summary
      post "/bootstrap-admin", E2EController, :create_bootstrap_admin
      post "/onboarding-user", E2EController, :create_onboarding_user

      # Loopback stub for the user portal — the real Zaq.UserPortal.Client points
      # its base_url here in e2e (see config/test.exs) so portal calls are
      # deterministic and never leave the box.
      get "/portal/onboarding/:slug", E2EController, :portal_onboarding_metadata
      post "/portal/onboarding", E2EController, :portal_onboard
      post "/portal/conflicts", E2EController, :register_portal_conflict
      post "/portal/offline", E2EController, :set_portal_offline
      post "/declined-portal-user", E2EController, :create_declined_portal_user
      get "/zaq-router-credential", E2EController, :get_zaq_router_credential
    end

    scope "/e2e", ZaqWeb do
      pipe_through :api_stream

      post "/llm/v1/chat/completions", E2EController, :fake_llm
      post "/llm/v1/systemone", E2EController, :fake_decisions
    end
  end

  if Application.compile_env(:zaq, :e2e, false) do
    scope "/e2e", ZaqWeb do
      pipe_through :api

      get "/health", E2EController, :health
      get "/telemetry/points", E2EController, :telemetry_points
      get "/logs/recent", E2EController, :logs_recent
    end
  end

  if Application.compile_env(:zaq, :dev_routes, false) do
    import Phoenix.LiveDashboard.Router
    import PhoenixStorybook.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: ZaqWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end

    scope "/" do
      storybook_assets()
    end

    scope "/" do
      pipe_through :browser
      live_storybook("/storybook", backend_module: ZaqWeb.Storybook)
    end
  end
end
