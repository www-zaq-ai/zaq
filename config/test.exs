import Config

# Configure your database
# Database name is derived from the current git branch so each worktree gets isolation automatically.
db_name_slug =
  case System.cmd("git", ["branch", "--show-current"], stderr_to_stdout: false) do
    {branch, 0} ->
      branch |> String.trim() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_")

    _ ->
      ""
  end

e2e? = System.get_env("E2E") == "1"
test_partition = System.get_env("MIX_TEST_PARTITION", "")
database_prefix = if e2e?, do: "zaq_test_e2e_", else: "zaq_test_"

# PostgreSQL identifiers are limited to 63 bytes. Merge-queue refs can exceed
# that alone; reserve suffix space and hash shortened slugs to retain isolation.
slug_budget = 63 - byte_size(database_prefix) - byte_size(test_partition)

db_name_slug =
  if byte_size(db_name_slug) > slug_budget do
    if slug_budget < 18 do
      raise "MIX_TEST_PARTITION leaves insufficient space for an isolated test database name"
    end

    hash =
      :crypto.hash(:sha256, db_name_slug)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    binary_part(db_name_slug, 0, slug_budget - 17) <> "_" <> hash
  else
    db_name_slug
  end

test_database = database_prefix <> db_name_slug <> test_partition

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :zaq, Zaq.Repo,
  types: Zaq.PostgrexTypes,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: test_database,
  pool: Ecto.Adapters.SQL.Sandbox,
  # Shared sandbox cases serialize real concurrent actors on one connection.
  # Avoid CoDel dropping legitimate short transactions at the production-sized
  # 50 ms queue target; query deadlines and explicit completion assertions remain.
  queue_target: 1_000,
  pool_size: System.schedulers_online() * 2

config :zaq, Oban,
  repo: Zaq.Repo,
  # Inline delivery would run transactional Connect notifications before commit.
  # Tests needing other workers inline must explicitly scope that execution.
  # The browser journeys too: they run the queues they need in their sandbox (Zaq.E2EPw.Case).
  testing: :manual

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :zaq, ZaqWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "ciF/5ckzC38nrulQi0vIRpenNCD4oSsnLdBCLJhfXQmaRz0e6/iD9T15avsW/pV8",
  server: e2e?

config :zaq, Zaq.Embedding.Client,
  dimension: 1536,
  req_options: [plug: {Req.Test, Zaq.Embedding.Client}]

config :zaq, :litellm_base_url, "http://litellm.test"

config :bcrypt_elixir, :log_rounds, 4

# --MOX--
config :zaq,
  document_processor: Zaq.DocumentProcessorMock,
  node_router: Zaq.NodeRouterMock

if e2e? do
  # The browser journeys exercise the real portal client (real Req requests), with each test's
  # own Req.Test stub (Zaq.E2E.PortalStub) in place of the network.
  config :zaq, :user_portal_base_url, "http://user-portal.test"

  config :zaq, Zaq.UserPortal.Client, req_options: [plug: {Req.Test, Zaq.UserPortal.Client}]
else
  # The portal client is always ClientMock in unit/integration tests. ConnCase
  # installs a per-process default stub (Mox.stub_with(ClientMock, ClientStub))
  # so tests that don't care about the portal get :unavailable without any setup,
  # while tests that exercise portal flows override it with their own
  # Mox.expect/stub (directly or via Zaq.PortalStubs). Choosing the client per
  # process via Mox — rather than a global Application env flip — keeps async
  # tests race-free.
  config :zaq, :user_portal_base_url, "http://user-portal.test"
  config :zaq, :user_portal_client, Zaq.UserPortal.ClientMock
end

config :zaq, Zaq.System.SecretConfig,
  encryption_key: "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=",
  key_id: "test-v1"

config :zaq, roles: [:bo, :ingestion, :storage, :agent, :channels, :engine]

config :zaq,
  license_runtime_key: true,
  skip_super_admin_seed: true,
  title_generation_enabled: false

# In test we don't send emails
config :zaq, Zaq.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :zaq, :workflows_enabled, true

# Make FileExplorer's existing default volume base explicit for real Disk
# datasource tests. Each test owns a uniquely named subdirectory, not a volume.
config :zaq, Zaq.Storage, base_path: "priv/documents"

if e2e? do
  # Each journey runs in its own SQL sandbox, which the browser's requests and LiveViews join
  # (Zaq.E2E.Sandbox).
  config :zaq, :sql_sandbox, true

  config :zaq,
    node_router: Zaq.NodeRouter,
    document_processor: Zaq.E2E.DocumentProcessorFake,
    pipeline_document_processor_module: Zaq.E2E.DocumentProcessorFake

  config :zaq, Zaq.Storage, base_path: "tmp/e2e_documents"
  config :zaq, :storage_volume_import, volumes: %{"default" => "."}

  # The browser suite (test/e2e_pw). SLOW=1 (or SLOW=<ms> from 100) runs headed with a delay of
  # 1 s (or <ms>) per action.
  slow = System.get_env("SLOW", "")

  slow_mo =
    case Integer.parse(slow) do
      _ when slow == "" -> 0
      {ms, _} when ms >= 100 -> ms
      _ -> 1000
    end

  config :playwright, :test,
    base_url: "http://localhost:4002",
    trace: :retain_on_failure,
    screenshot: :only_on_failure,
    video: :retain_on_failure,
    headless: slow == "",
    launch_options: [slow_mo: slow_mo],
    expect: [timeout: if(System.get_env("CI"), do: 20_000, else: 15_000)]
end

if File.exists?("config/test.secret.exs"), do: import_config("test.secret.exs")
