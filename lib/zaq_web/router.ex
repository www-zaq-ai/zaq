# lib/zaq_web/router.ex

defmodule ZaqWeb.Router do
  use ZaqWeb, :router

  import JidoStudio.Router
  import WebWidget.Router

  # The browser journeys' sandbox (E2E=1) comes before the hooks that query the database.
  # LiveViews outside a live_session get it from `use ZaqWeb, :live_view`.
  @sandbox_hooks if Application.compile_env(:zaq, :sql_sandbox, false),
                   do: [Zaq.E2E.Sandbox],
                   else: []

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

    live_session :people_login,
      on_mount: @sandbox_hooks ++ [{ZaqWeb.Live.People.AuthHook, :public}] do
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

    live_session :people,
      on_mount: @sandbox_hooks ++ [{ZaqWeb.Live.People.AuthHook, :default}] do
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

    live_session :bo, on_mount: @sandbox_hooks ++ [{ZaqWeb.Live.BO.AuthHook, :default}] do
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
      on_mount:
        @sandbox_hooks ++
          [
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
      on_mount:
        @sandbox_hooks ++
          [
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
