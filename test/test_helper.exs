# :paradedb tests need a ParadeDB-enabled Postgres; the test-paradedb CI job
# re-includes them via `mix test --include paradedb`.
# :real_browser runs explicitly with the pinned agent-browser CLI and Chromium.
# :commercial_gateway is optional real-Rust interoperability, never a CI prerequisite.
# :protobuf runs explicitly with the pinned protoc compiler.
# :e2e is the browser suite (test/e2e_pw), run with E2E=1 against the endpoint in this VM:
# see docs/e2e-testing.md.
exclude = [
  :integration,
  :paradedb,
  :real_browser,
  :commercial_gateway,
  :handover_fixture,
  :protobuf
]

if System.get_env("E2E") == "1" do
  for asset <- ["priv/static/assets/js/app.js", "priv/static/assets/css/app.css"],
      not File.exists?(asset) do
    raise ~s|Missing #{asset}. Run "mix assets.setup && mix assets.build" before E2E.|
  end

  {:ok, _} = Zaq.E2E.ProcessorState.start_link()
  {:ok, _} = Zaq.E2E.FakeLLM.start()
  # Telemetry points of all journeys would mix in this node-wide buffer, which no test's sandbox
  # can own. The journeys' dashboards read the rollups they seed.
  :ok = Supervisor.terminate_child(Zaq.Engine.Telemetry.Supervisor, Zaq.Engine.Telemetry.Buffer)
  # Committed before the tests' sandboxes exist: the state every journey starts from.
  Zaq.E2EPw.Baseline.seed!()
  Ecto.Adapters.SQL.Sandbox.mode(Zaq.Repo, :manual)
  # Playwright Test's 30 s test timeout, as the journeys had.
  ExUnit.start(exclude: exclude, timeout: 30_000)
else
  ExUnit.start(exclude: [:e2e | exclude], capture_log: true)
  Ecto.Adapters.SQL.Sandbox.mode(Zaq.Repo, :manual)
  Registry.start_link(keys: :unique, name: Zaq.Engine.Workflows.RunRegistry)
  Logger.put_module_level(Postgrex.Protocol, :none)
  Logger.put_module_level(Task.Supervised, :none)
end
