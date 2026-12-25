import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/zaq start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if lifecycle_engine = System.get_env("ZAQ_RESOURCE_LIFECYCLE_ENGINE_NODE") do
  config :zaq, :resource_lifecycle_engine_node, lifecycle_engine
end

if System.get_env("PHX_SERVER") do
  config :zaq, ZaqWeb.Endpoint, server: true
end

extension_settings =
  case System.get_env("ZAQ_EXTENSION_SHARED_ROOT") do
    nil -> []
    root -> [shared_root: root]
  end

config :zaq, Zaq.Engine.Extension.Client, extension_settings

llm_pool_size =
  System.get_env("REQ_LLM_POOL_SIZE") || System.get_env("REQ_LLM_POOL_COUNT") || "50"

llm_pool_size =
  case Integer.parse(llm_pool_size) do
    {size, ""} when size > 0 -> size
    _ -> raise "REQ_LLM_POOL_SIZE (or legacy REQ_LLM_POOL_COUNT) must be a positive integer"
  end

config :req_llm,
  finch: [
    name: ReqLLM.Finch,
    pools: %{
      :default => [
        # ReqLLM recommends HTTP/1-only pools for broad provider compatibility and
        # to avoid Finch mixed-protocol ALPN issues with large LLM request bodies.
        protocols: [:http1],
        # One queue shares all capacity; random one-slot shards strand requests
        # behind long-running streams even when other shards are idle.
        size: llm_pool_size,
        count: 1
      ]
    }
  ]

config :zaq, gateway_ui_licensing: System.get_env("ZAQ_GATEWAY_UI_LICENSING", "false") == "true"

if config_env() == :prod do
  config :zaq, ZaqWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

  # Portal/LiteLLM URLs default to the live services in prod. dev/test keep their
  # own defaults from config/{dev,test}.exs — runtime.exs only touches these keys
  # in prod, so it never clobbers those compile-time values.
  config :zaq,
    user_portal_base_url: System.get_env("USER_PORTAL_BASE_URL", "https://portal.zaq.ai"),
    litellm_base_url: System.get_env("LITELLM_BASE_URL", "https://llm.zaq.ai"),
    workflows_enabled: System.get_env("WORKFLOWS_ENABLED", "false") == "true"

  # Secret-at-rest encryption (SMTP passwords, AI provider keys, MCP secrets — any
  # Zaq.Types.EncryptedString field). Required and validated at boot so a missing
  # or malformed key aborts startup instead of failing later when a secret is saved
  # (e.g. orphaning a user-portal account during onboarding).
  # - key must represent exactly 32 bytes (raw 32-byte, base64-32-byte, or 64-char hex)
  # - SYSTEM_CONFIG_ENCRYPTION_KEY_ID is metadata for key rotation (default: v1)
  system_config_encryption_key =
    case System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY") do
      nil ->
        raise """
        environment variable SYSTEM_CONFIG_ENCRYPTION_KEY is missing.
        must represent exactly 32 bytes (raw 32-byte, base64-32-byte, or 64-char hex)
        """

      key ->
        if String.trim(key) == "" do
          raise """
          environment variable SYSTEM_CONFIG_ENCRYPTION_KEY is missing.
          must represent exactly 32 bytes (raw 32-byte, base64-32-byte, or 64-char hex)
          """
        else
          key
        end
    end

  config :zaq, Zaq.System.SecretConfig,
    encryption_key: system_config_encryption_key,
    key_id: System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY_ID", "v1")

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :zaq, Zaq.Repo,
    url: database_url,
    database_ssl_ca_cert_file: System.get_env("ZAQ_DATABASE_SSL_CA_CERT_FILE"),
    types: Zaq.PostgrexTypes,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"
  base_url_scheme = System.get_env("BASE_URL_SCHEME", "https")
  config :zaq, :base_url, System.get_env("BASE_URL", "#{base_url_scheme}://#{host}")

  config :zaq, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :zaq, ZaqWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # -- Storage volumes --
  # LLM, Embedding, Image-to-Text, and Ingestion settings are managed via the
  # back-office UI at /bo/system-config and persisted in the database.
  # Only volume mounts (infrastructure-level) are configured here.
  storage_volumes_env =
    System.get_env("STORAGE_VOLUMES") || System.get_env("INGESTION_VOLUMES", "/")

  storage_volumes_base =
    System.get_env("STORAGE_VOLUMES_BASE") ||
      System.get_env("INGESTION_VOLUMES_BASE", "/zaq/volumes")

  storage_volumes =
    if storage_volumes_env != "/" do
      storage_volumes_env
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Map.new(fn name -> {name, name} end)
    else
      %{}
    end

  config :zaq, :storage_volume_import, volumes: storage_volumes

  config :zaq, Zaq.Storage, base_path: storage_volumes_base

  # -- Oban --
  config :zaq, Oban,
    repo: Zaq.Repo,
    queues: [
      ingestion: String.to_integer(System.get_env("OBAN_INGESTION_CONCURRENCY", "3")),
      ingestion_chunks:
        String.to_integer(System.get_env("OBAN_INGESTION_CHUNKS_CONCURRENCY", "6")),
      ingestion_reconciliation: 2,
      conversations: String.to_integer(System.get_env("OBAN_CONVERSATIONS_CONCURRENCY", "5")),
      connect_maintenance: 1,
      connect_credential_notifications: 1,
      scheduled_actions:
        String.to_integer(System.get_env("OBAN_SCHEDULED_ACTIONS_CONCURRENCY", "5")),
      telemetry: String.to_integer(System.get_env("OBAN_TELEMETRY_CONCURRENCY", "5")),
      telemetry_remote:
        String.to_integer(System.get_env("OBAN_TELEMETRY_REMOTE_CONCURRENCY", "3")),
      channels: String.to_integer(System.get_env("OBAN_CHANNELS_CONCURRENCY", "10")),
      default: 10
    ],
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
    crontab: []

  # -- Knowledge Gap (paid feature, wiring) --
  config :zaq,
    sme_channel_id: System.get_env("SME_CHANNEL_ID", "barndiimztra5dg66x51dk7s9h"),
    knowledge_gap_immediate_threshold:
      String.to_integer(System.get_env("KNOWLEDGE_GAP_IMMEDIATE_THRESHOLD", "3")),
    default_business_id: System.get_env("DEFAULT_BUSINESS_ID")

  # ## SSL Support
  #
  # The default listener is HTTP behind a TLS-terminating reverse proxy.
  # See README's production HTTPS guide for PHX_HOST and forwarded-header setup.
  # To terminate TLS directly in Phoenix instead, add the `https` key
  # to your endpoint configuration and rebuild the release:
  #
  #     config :zaq, ZaqWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # config/prod.exs already enables force_ssl and HSTS, with local HTTP
  # exceptions for localhost and 127.0.0.1. force_ssl is compile-time config;
  # BASE_URL and BASE_URL_SCHEME do not change endpoint TLS or SSL enforcement.
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :zaq, Zaq.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://hexdocs.pm/swoosh/Swoosh.html#module-installation for details.
end
