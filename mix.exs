defmodule Zaq.MixProject do
  use Mix.Project

  def project do
    [
      app: :zaq,
      version: "0.19.2",
      source_url: "https://github.com/www-zaq-ai/zaq",
      homepage_url: "https://www-zaq-ai.github.io/zaq/",
      licenses: ["AGPL-3.0-only"],
      links: %{
        "GitHub" => "https://github.com/www-zaq-ai/zaq",
        "Commercial License" => "mailto:license@zaq.ai"
      },
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      dialyzer: [
        flags: [:unmatched_returns, :error_handling, :underspecs],
        # This will use your ignore file
        ignore_warnings: ".dialyzer_ignore.exs"
      ],
      compilers: extra_compilers(Mix.env()) ++ [:phoenix_live_view] ++ Mix.compilers(),
      boundary: [
        default: [
          type: :relaxed
        ]
      ],
      listeners: [Phoenix.CodeReloader],
      test_coverage: [tool: ExCoveralls],
      test_ignore_filters: [~r"^test/repro/.*\.exs$"],
      docs: docs()
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Zaq.Application, []},
      extra_applications: [:logger, :runtime_tools, :crypto]
    ]
  end

  def cli do
    [
      preferred_envs: [
        precommit: :test,
        e2e: :test,
        docs: :docs,
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.json": :test
      ]
    ]
  end

  defp extra_compilers(env) when env in [:dev, :test], do: [:boundary]
  defp extra_compilers(_env), do: []

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:dev), do: ["lib", "lib/dev"]
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(:docs), do: ["lib"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.3"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_storybook, "~> 1.0"},
      {:phoenix_live_view, "~> 1.2"},
      # Supervised-host candidate; switch to main after upstream merge and host acceptance.
      {:web_widget,
       github: "www-zaq-ai/web_widget", ref: "42b7ef71fd43bb62562c05e9f29581e8152a89cb"},
      {:lazy_html, ">= 0.1.0"},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:gen_smtp, "~> 1.2"},
      {:req, "~> 0.6", override: true},
      # Preserve trailers on empty chunked HTTP/1.1 responses (sneako/finch#412).
      # Remove this override when a compatible Hex release contains the fix (zaq-bjp).
      {:finch, github: "sneako/finch", branch: "main", override: true},
      {:grpc, "~> 1.1.0"},
      {:grpc_server, "~> 1.1.0", only: :test},
      {:gun, "~> 2.7.0"},
      {:protobuf, "~> 0.17"},
      # Wake queued Finch callers after borrower cancellation (upstream PR #54).
      # Replace this pin with a Hex release containing the fix when available.
      {:nimble_pool,
       github: "dashbitco/nimble_pool",
       ref: "23326be3b9742d22ad11774a408b830e4b882a43",
       override: true},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:mime, "~> 2.0"},
      {:jsonc, "~> 0.9.0"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:bcrypt_elixir, "~> 3.0"},
      {:hammer, "~> 7.5.0"},
      {:pgvector, "~> 0.3.1"},
      {:oban, "~> 2.20.3"},
      {:mdex, "~> 0.15.0"},
      {:nimble_csv, "~> 1.2"},
      {:mailroom, "~> 0.7.1"},
      {:lingua, "~> 0.3.6"},
      {:stream_data, "~> 1.3"},
      {:sage, "~> 0.6.3"},

      # Jido Ecosystem
      {:llm_db, "~> 2026.5", runtime: false, override: true},
      # https://github.com/agentjido/llmdb/pull/389
      # {:llm_db, github: "agentjido/llmdb", runtime: false, override: true},
      {:jido, "~> 2.4"},
      {:jido_action, github: "agentjido/jido_action", branch: "main", override: true},
      {:lua, "~> 1.0.2"},
      # {:jido_chat, "~> 1.0"},
      # {:jido_chat,
      #  path: "/Users/julien/Documents/Repos/Github/OSS/jido/chat/jido_chat", override: true},
      {:jido_chat, "~> 1.2.0"},
      {:jido_chat_discord, "~> 1.0"},
      # {:jido_chat_mattermost,
      #  path: "/Users/julien/Documents/Repos/Github/OSS/jido/chat/jido_chat_mattermost",
      #  override: true},
      {:jido_chat_mattermost, github: "www-zaq-ai/jido_chat_mattermost", branch: "main"},
      # {:nostrum, "~> 0.10", only: [:dev, :prod]}
      # {:jido_chat_telegram,
      #  path: "/Users/julien/Documents/Repos/Github/OSS/jido/chat/jido_chat_telegram",
      #  override: true},
      {:jido_chat_telegram, github: "agentjido/jido_chat_telegram", branch: "main"},
      {:jido_ai, github: "agentjido/jido_ai", branch: "main", override: true},
      # {:jido_ai, path: "/Users/julien/Documents/Repos/Github/OSS/jido/jido_ai", override: true},
      # Bump zoi to avoid conflicts with deps using the old 0.17.1 (jido_connect)
      {:zoi, "~> 0.18.11", override: true},
      {:jido_mcp, "~> 1.1.0"},
      {:jido_studio, github: "agentjido/jido_studio"},
      {:jido_runic, github: "agentjido/jido_runic", branch: "main"},
      {:gen_stage, "~> 1.2"},
      {:flow, "~> 1.2"},
      # {:req_llm, "~> 1.16"},
      # https://github.com/agentjido/req_llm/pull/1257
      {:req_llm, github: "agentjido/req_llm", override: true},
      # {:jido_connect,
      #  path:
      #    "/Users/julien/Documents/Repos/Github/OSS/jido/connect/jido_connect/apps/jido_connect",
      #  override: true},
      # {:jido_connect_google_drive,
      #  path:
      #    "/Users/julien/Documents/Repos/Github/OSS/jido/connect/jido_connect/apps/jido_connect_google_drive",
      #  override: true},
      {:jido_connect,
       github: "agentjido/jido_connect",
       branch: "main",
       sparse: "apps/jido_connect",
       override: true},
      {:jido_connect_google,
       github: "agentjido/jido_connect",
       branch: "main",
       sparse: "apps/jido_connect_google",
       override: true},
      {
        :jido_connect_google_drive,
        # Temporary: pinned until the upstream main-branch Google Drive regression is fixed.
        # Tracked: https://github.com/agentjido/jido_connect/issues/45
        # ref: "548dc6423fb80e2bed6d2a77ec92aca72cb87aa2",
        github: "jfayad/jido_connect",
        branch: "jido_con-l3g/google-drive-upload",
        sparse: "apps/jido_connect_google_drive",
        override: true
      },
      {:jido_connect_google_sheets,
       github: "agentjido/jido_connect",
       branch: "main",
       sparse: "apps/jido_connect_google_sheets",
       override: true},

      # Dev/Test
      {:boundary, "~> 0.11.0", runtime: false},
      {:credo, "~> 1.7.13", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :docs], runtime: false},
      {:ex_dna, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.2", only: [:dev, :test], runtime: false},
      {:git_hooks, "~> 0.8", only: :dev, runtime: false},
      {:git_ops, "~> 2.9", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.22", only: [:dev], runtime: false},
      {:excoveralls, "~> 0.18.5", only: :test},
      {:mox, "~> 1.2", only: :test},
      {:playwright, "~> 1.65", hex: :playwright_ex, only: [:dev, :test]}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: [
        "deps.get",
        "ecto.setup",
        "assets.setup",
        "assets.build",
        "zaq.python.fetch"
      ],
      # Use the following script when you want to clone your main DB into your branch work
      "setup.branch": &setup_branch/1,
      "ecto.setup": ["ecto.create", "db.extensions", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "db.extensions --quiet", "ecto.migrate --quiet", "test"],
      e2e: &e2e/1,
      storybook: ["cmd npm --prefix test/e2e run test:storybook"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile"] ++ tailwind_builds() ++ ["esbuild zaq"],
      "assets.deploy": [
        "tailwind zaq --minify",
        "esbuild zaq --minify",
        "phx.digest"
      ],
      precommit: [
        "format --check-formatted",
        "credo --strict",
        "compile --warnings-as-errors",
        "test --stale"
      ],
      q: ["quality"],
      qf: ["quality.fast"],
      "quality.fast": [
        "format --check-formatted",
        "hooks.verify",
        "docs --warnings-as-errors",
        "compile --warnings-as-errors",
        "credo --strict"
      ],
      quality: [
        "format",
        "hooks.verify",
        "credo --strict",
        "deps.unlock --unused",
        "docs --warnings-as-errors",
        "compile --warnings-as-errors"
        # "doctor --summary --raise"
        # "dialyzer"
      ],
      coverup: fn args ->
        # call mix coverup [threshold|95] [limit|20]
        {threshold, limit} =
          case args do
            [threshold, limit] -> {threshold, limit}
            [threshold] -> {threshold, "20"}
            _ -> {"95", "20"}
          end

        command = """
        {
        git --no-pager diff --name-only --diff-filter=AMR main...HEAD
        git --no-pager diff --name-only --diff-filter=AMR
        git --no-pager diff --cached --name-only --diff-filter=AMR
        } |
        grep '^lib/.*\\.ex$' |
        sort -u |
        while read -r file; do
          jq -r \
            --arg file "$file" \
            --argjson threshold "#{threshold}" '
              .source_files[]
              | select(.name == $file)
              | {
                  file: .name,
                  covered: ([.coverage[] | select(. != null and . > 0)] | length),
                  relevant: ([.coverage[] | select(. != null)] | length),
                  missed: [.coverage | to_entries[] | select(.value == 0) | .key + 1]
                }
              | select(.relevant > 0)
              | .percent = ((.covered * 100 / .relevant))
              | select(.percent < $threshold)
              | "\\(.percent) \\(.file) — \\(.percent | floor)% — missed line numbers: \\(.missed | join(", "))"
            ' cover/excoveralls.json
        done |
        sort -n |
        head -n #{limit} |
        cut -d' ' -f2-
        """

        Mix.shell().cmd(command)
      end
    ]
  end

  defp tailwind_builds do
    if Mix.env() == :dev,
      do: ["tailwind zaq", "tailwind zaq_dev"],
      else: ["tailwind zaq"]
  end

  defp setup_branch(args) do
    source_db =
      case args do
        [] -> "zaq_main"
        [db_name] -> db_name
        _ -> Mix.raise("Usage: mix setup.branch [source_db]")
      end

    Mix.Task.run("deps.get")
    Mix.Task.run("ecto.create")
    Mix.Task.run("db.copy", [source_db])
    Mix.Task.run("db.extensions")
    Mix.Task.run("ecto.migrate")
    Mix.Task.run("assets.setup")
    Mix.Task.run("assets.build")
    Mix.Task.run("zaq.python.fetch")
  end

  # mix e2e [mix test args]: builds the assets, bootstraps the E2E database, then runs the
  # browser suite (test/e2e_pw, or the test/ paths given) against the E2E server on :4002.
  defp e2e(args) do
    env = [
      {"PORT", "4002"},
      {"MIX_ENV", "test"},
      {"E2E", "1"},
      {"MIX_BUILD_PATH", "_build/test-e2e"}
    ]

    tasks = [
      ["assets.setup"],
      ["assets.build"],
      ["ecto.create", "--quiet"],
      ["db.extensions", "--quiet"],
      ["ecto.migrate", "--quiet"],
      ["run", "test/support/e2e/bootstrap.exs"],
      # No --only e2e: it would override a path's :line filter. test/e2e_pw holds only :e2e tests.
      [
        "test"
        | if(Enum.any?(args, &String.starts_with?(&1, "test/")),
            do: args,
            else: ["test/e2e_pw" | args]
          )
      ]
    ]

    for task <- tasks do
      {_, status} = System.cmd("mix", task, env: env, into: IO.stream())
      if status != 0, do: Mix.raise("mix #{Enum.join(task, " ")} failed")
    end
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "docs/database-setup.md"],
      assets: %{"docs/images" => "docs/images"},
      groups_for_modules: [
        Channels: [~r/^Zaq\.Channels(\.|$)/],
        Agent: [~r/^Zaq\.Agent(\.|$)/],
        Engine: [~r/^Zaq\.Engine(\.|$)/],
        BackOffice: [
          ~r/^Zaq\.Bo(\.|$)/,
          ~r/^ZaqWeb\.Components(\.|$)/,
          ~r/^ZaqWeb\.Live\.BO(\.|$)/
        ],
        Ingestion: [~r/^Zaq\.Ingestion(\.|$)/],
        System: [~r/^Zaq\.System(\.|$)/],
        Accounts: [~r/^Zaq\.Accounts(\.|$)/],
        License: [~r/^Zaq\.License(\.|$)/]
      ]
    ]
  end
end
