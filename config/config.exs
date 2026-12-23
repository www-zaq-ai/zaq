# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Linked-device messaging sessions are intentionally volatile, including the schema.
config :mnesia, schema_location: :ram

# OAuth callback query values are credentials, including opaque one-use state.
config :phoenix, :filter_parameters, ["password", "token", "secret", "code", "state"]

# LiveView's mount logger inspects the entire shared cookie session without
# Phoenix parameter filtering. Keep other diagnostics, but never compile this
# raw-session dump into a release (including BO mounts carrying a People token).
config :logger, :compile_time_purge_matching, [
  [module: Phoenix.LiveView.Logger, function: "lv_mount_start/4"]
]

config :zaq, :channels, %{
  mattermost: %{
    bridge: Zaq.Channels.JidoChatBridge,
    adapter: Jido.Chat.Mattermost.Adapter,
    ingress_mode: :websocket,
    sink_mfa: {Zaq.Channels.JidoChatBridge, :from_listener, []}
  },
  # slack: %{bridge: Zaq.Channels.JidoChatBridge, adapter: Jido.Chat.Slack.Adapter, ingress_mode: :websocket},
  discord: %{
    bridge: Zaq.Channels.JidoChatBridge,
    adapter: Jido.Chat.Discord.Adapter,
    ingress_mode: :gateway,
    sink_mfa: {Zaq.Channels.JidoChatBridge, :from_listener, []}
  },
  telegram: %{
    bridge: Zaq.Channels.JidoChatBridge,
    adapter: Jido.Chat.Telegram.Adapter,
    ingress_mode: :webhook
  },
  whatsapp: %{
    bridge: Zaq.Channels.JidoChatBridge,
    adapter: Jido.Chat.WhatsApp.Adapter,
    ingress_mode: :linked_device
  },
  google_drive: %{
    bridge: Zaq.Channels.JidoConnectBridge,
    integration: Jido.Connect.Google.Drive
  },
  sharepoint: %{
    bridge: Zaq.Channels.JidoConnectBridge,
    integration: Jido.Connect.Sharepoint
  },
  email: %{
    bridge: Zaq.Channels.EmailBridge,
    adapter: Zaq.Channels.EmailBridge.ImapAdapter,
    message_format: :html
  },
  web: %{bridge: Zaq.Channels.WebBridge},
  web_widget: %{
    bridge: Zaq.Channels.WebBridge,
    adapter: WebWidget.HostAdapter
  },
  disk: %{bridge: Zaq.Channels.DiskBridge}
}

config :zaq,
  ecto_repos: [Zaq.Repo],
  codex_oauth_client_id: "app_EMoamEEZ73f0CkXaXp7hrann",
  generators: [timestamp_type: :utc_datetime]

config :mime, :types, %{
  "audio/flac" => ["flac"],
  "audio/mp4" => ["m4a"],
  "audio/ogg" => ["oga", "ogg"],
  "application/jsonc" => ["jsonc"],
  "application/vnd.zaq-license" => ["zaq-license"]
}

config :zaq, Oban,
  repo: Zaq.Repo,
  queues: [
    ingestion: 3,
    ingestion_chunks: 6,
    ingestion_reconciliation: 2,
    default: 10,
    conversations: 5,
    connect_maintenance: 1,
    connect_credential_notifications: 1,
    scheduled_actions: 5,
    telemetry: 5,
    telemetry_remote: 3,
    channels: 10
  ],
  crontab: [],
  plugins: [
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(30)},
    {Zaq.Oban.DynamicCron,
     crontab: [
       {"* * * * *", Zaq.Engine.Telemetry.Workers.AggregateRollupsWorker},
       {"*/10 * * * *", Zaq.Engine.Telemetry.Workers.PushRollupsWorker},
       {"*/10 * * * *", Zaq.Engine.Telemetry.Workers.PullBenchmarksWorker},
       {"*/5 * * * *", Zaq.Engine.Connect.GrantRefreshSchedulerWorker},
       {"*/5 * * * *", Zaq.Engine.Connect.SecretReconciliationWorker},
       {"0 * * * *", Zaq.Engine.Telemetry.Workers.PrunePointsWorker},
       {"*/5 * * * *", Zaq.Ingestion.ReconcileJobsWorker},
       {"0 4 * * *", Zaq.Oban.PruneTrackedJobs},
       {"0 3 * * *", Zaq.System.UpdateBadgeWorker}
     ]}
  ],
  shutdown_grace_period: :timer.seconds(10)

# Configure the endpoint
config :zaq, ZaqWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: ZaqWeb.ErrorHTML, json: ZaqWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Zaq.PubSub,
  live_view: [signing_salt: "4Hg9E83u"]

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :zaq, Zaq.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  zaq: [
    args:
      ~w(js/app.js js/storybook.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  zaq: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ],
  zaq_dev: [
    args: ~w(
      --input=assets/css/app.dev.css
      --output=priv/static/assets/css/app.dev.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [
    :request_id,
    :event_id,
    :challenge_id,
    :phase,
    :category,
    :error_type,
    :exception_type,
    :source_module,
    :source_function,
    :source_arity,
    :workflow_id,
    :run_id,
    :trigger_type,
    :step_name,
    :step_index,
    :module,
    :step_count,
    :failed_steps,
    :unreached_leaves,
    :duration_ms,
    :error,
    :total_items,
    :total_chunks,
    :batch_size,
    :strategy,
    :delivery_mode,
    :field,
    :process_steps,
    :post_process_steps,
    :pipeline_steps,
    :successful_chunks,
    :failed_chunks,
    :successful,
    :failed,
    :chunk_index,
    :chunk_size,
    :outcome,
    :reason
  ]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :jido_studio,
  auto_start_runtime: false,
  jido_instance: Zaq.Agent.Jido

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
