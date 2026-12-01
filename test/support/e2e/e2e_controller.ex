defmodule ZaqWeb.E2EController do
  @moduledoc false

  use ZaqWeb, :controller

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.Addons.FeatureStore
  alias Zaq.Agent.MCP
  alias Zaq.E2E.{ChannelHistoryFixture, LogCollector, PortalState, ProcessorState, Reset}
  alias Zaq.E2E.PromptTemplateFixture
  alias Zaq.E2E.TelemetryFixtures
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Telemetry
  alias Zaq.Engine.Telemetry.Rollup
  alias Zaq.Ingestion.{Chunk, Document, FTSBackend, IngestChunkJob, IngestJob}
  alias Zaq.Repo
  alias Zaq.System, as: SystemContext
  alias Zaq.TestSupport.OpenAIStub
  alias Zaq.UserPortal.Provisioner

  @e2e_enabled Application.compile_env(:zaq, :e2e, false)
  @zaq_router_e2e_api_key "e2e-zaq-router-key"
  @decision_questions %{
    "team" => %{
      "type" => "choice",
      "instructions" => "Which team?",
      "criteria" => %{"billing" => "Payments", "support" => "Technical problems"}
    },
    "refund" => %{"type" => "boolean", "instructions" => "Is a refund requested?"},
    "urgency" => %{
      "type" => "score",
      "instructions" => "Assess urgency",
      "criteria" => ["Routine", "Critical"]
    }
  }

  # Final safety net — routes compile away in prod, but this guards at action level too.
  def action(conn, _) do
    if @e2e_enabled do
      apply(__MODULE__, action_name(conn), [conn, conn.params])
    else
      conn |> put_status(:not_found) |> json(%{error: "not found"}) |> halt()
    end
  end

  # GET /e2e/processor/fail
  def fail(conn, params) do
    count = params |> Map.get("count", "1") |> String.to_integer()
    ProcessorState.set_fail(count)
    json(conn, %{ok: true, fail_count: count})
  end

  # GET /e2e/processor/reset
  def reset(conn, _params) do
    ProcessorState.reset()
    json(conn, %{ok: true})
  end

  # POST /e2e/reset — describe-level teardown. Truncates mutable tables and
  # re-seeds the deterministic fixtures bootstrap.exs creates.
  def reset_all(conn, _params) do
    :ok = Reset.run()
    json(conn, %{ok: true})
  end

  # POST /e2e/channel-history — seed the approved PR A browser journey.
  def seed_channel_history(conn, _params), do: json(conn, ChannelHistoryFixture.seed!())

  def seed_prompt_template_defaults(conn, _params),
    do: json(conn, PromptTemplateFixture.seed!())

  def publish_prompt_template_defaults(conn, %{"body" => body}) when is_binary(body) do
    :ok = PromptTemplateFixture.publish!(body)
    json(conn, %{ok: true})
  end

  # Describe-local prerequisites for existing People channel journeys. Disabled
  # connectors make administration available without starting provider listeners.
  def seed_people_connectors(conn, _params) do
    {:ok, email} = ChannelConfig.resolve_notification_smtp(enabled: false)

    {:ok, telegram} =
      ChannelConfig.upsert_by_provider("telegram", %{
        name: "E2E People Telegram",
        kind: "retrieval",
        enabled: false,
        url: "https://telegram.example.invalid",
        token: "e2e-not-a-real-token"
      })

    json(conn, %{email: email.id, telegram: telegram.id})
  end

  # E2E-only presentation fixture. The fake processor cannot produce per-chunk
  # indexing errors; real detector/indexing/retry behavior is tested with ExUnit.
  def multilingual_summary(conn, %{"content" => content, "phase" => phase})
      when is_binary(content) and phase in ["partial", "recovered"] do
    case Repo.get_by(Document, content: content) do
      %Document{} = document ->
        put_multilingual_progress!(document, phase)

        analyzer =
          if FTSBackend.impl() == FTSBackend.ParadeDB,
            do: "default analyzer",
            else: "simple fallback"

        json(conn, %{ok: true, phase: phase, analyzer: analyzer})

      nil ->
        conn |> put_status(:not_found) |> json(%{error: "ingested document not found"})
    end
  end

  def multilingual_summary(conn, _params),
    do: conn |> put_status(:bad_request) |> json(%{error: "invalid summary fixture"})

  defp put_multilingual_progress!(document, phase) do
    job =
      Repo.get_by!(IngestJob,
        document_id: document.id,
        inserted_at: document.chunk_refresh_started_at
      )

    indexed = if phase == "partial", do: 2, else: 3

    {status, failed} =
      if indexed == 2, do: {"completed_with_errors", [3]}, else: {"completed", []}

    Repo.transaction(fn ->
      Chunk.delete_by_document(document.id)
      add_multilingual_children!(job, indexed)

      job
      |> IngestJob.changeset(%{
        status: status,
        total_chunks: 3,
        ingested_chunks: indexed,
        chunks_count: indexed,
        failed_chunks: length(failed),
        failed_chunk_indices: failed
      })
      |> Repo.update!()
    end)
  end

  defp add_multilingual_children!(job, indexed) do
    payloads =
      ~w(english french arabic)
      |> Enum.map(&%{"language" => &1})
      |> Enum.with_index(1)

    IngestChunkJob.upsert_many(job.id, job.document_id, payloads)

    Enum.each(payloads, fn {payload, index} ->
      child = Repo.get_by!(IngestChunkJob, ingest_job_id: job.id, chunk_index: index)

      attrs =
        if index <= indexed do
          {:ok, _} =
            Chunk.create(%{
              document_id: job.document_id,
              chunk_index: index,
              content: "Sample #{index}",
              language: payload["language"],
              metadata: %{"search_configuration" => "simple"}
            })

          %{status: "completed"}
        else
          %{status: "failed_final", error: "Embedding unavailable"}
        end

      Repo.update!(IngestChunkJob.changeset(child, attrs))
    end)
  end

  # POST /e2e/telemetry/llm-performance — seed deterministic dashboard rankings.
  # Pass {"mode": "clear"} to exercise empty-state behavior.
  def seed_llm_performance(conn, params) do
    clear? = Map.get(params, "mode") == "clear"

    TelemetryFixtures.reset_llm_performance!(fn ->
      unless clear?, do: seed_llm_performance_rollups()
    end)

    json(conn, %{ok: true, mode: if(clear?, do: "clear", else: "seed")})
  end

  defp seed_llm_performance_rollups do
    people =
      [
        "Ada Lovelace",
        "Grace Hopper",
        "Katherine Johnson",
        "Margaret Hamilton",
        "Evelyn Boyd",
        "Mary Jackson"
      ]
      |> Enum.map(fn full_name ->
        {:ok, person} = People.create_person(%{"full_name" => full_name, "incomplete" => false})
        person
      end)

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    [
      {"alpha", 1_000.0, 1.0},
      {"bravo", 900.0, 2.0},
      {"charlie", 800.0, 3.0},
      {"delta", 700.0, 4.0},
      {"echo", 600.0, 5.0},
      {"foxtrot", 100.0, 10.0}
    ]
    |> Enum.zip(people)
    |> Enum.each(&insert_llm_performance_rollups(&1, now))

    insert_e2e_rollup!(
      "qa.tokens.total",
      300.0,
      3,
      DateTime.add(now, -2 * 86_400, :second),
      %{"request_id" => "legacy-e2e"}
    )
  end

  defp insert_llm_performance_rollups({{model, tokens, calls}, person}, now) do
    agent_id = if model in ["alpha", "bravo", "charlie"], do: 101, else: 202
    agent_name = if agent_id == 101, do: "Support Agent", else: "Research Agent"

    dimensions = %{
      "configured_agent_id" => agent_id,
      "configured_agent_name" => agent_name,
      "llm_provider" => "openai",
      "llm_usage_attribution" => "v1",
      "model" => "e2e-#{model}",
      "person_id" => person.id
    }

    insert_e2e_rollup!("qa.llm.call.count", calls, 1, now, dimensions)
    insert_e2e_rollup!("qa.llm.tokens.prompt", tokens * 0.6, 1, now, dimensions)
    insert_e2e_rollup!("qa.llm.tokens.completion", tokens * 0.4, 1, now, dimensions)
    insert_e2e_rollup!("qa.llm.tokens.total", tokens, 1, now, dimensions)
  end

  defp insert_e2e_rollup!(metric_key, value_sum, value_count, bucket_start, dimensions) do
    Repo.insert!(%Rollup{
      metric_key: metric_key,
      bucket_start: bucket_start,
      bucket_size: "10m",
      source: "local",
      dimensions: dimensions,
      dimension_key: Telemetry.dimension_key(dimensions),
      value_sum: value_sum,
      value_count: value_count,
      value_min: value_sum,
      value_max: value_sum,
      last_value: value_sum,
      last_at: bucket_start
    })
  end

  # POST /e2e/addon-package — seed in-memory add-on package data for dashboard E2E.
  # JSON body: pass `"clear": true` to clear only the feature store (unusual — prefer POST /e2e/reset).
  # Otherwise requires string-keyed addon map: "company_name", "license_key", "expires_at", "features" (list).
  def seed_addon_package(conn, params) do
    if truthy_clear?(Map.get(params, "clear")) do
      :ok = FeatureStore.clear()
      json(conn, %{ok: true, cleared: true})
    else
      seed_addon_package_when_present(conn, params)
    end
  end

  defp seed_addon_package_when_present(conn, params) do
    company = Map.get(params, "company_name")

    if is_binary(company) and company != "" do
      :ok = FeatureStore.store(params, [])
      json(conn, %{ok: true})
    else
      conn
      |> put_status(:bad_request)
      |> json(%{error: "missing or empty company_name"})
    end
  end

  defp truthy_clear?(true), do: true
  defp truthy_clear?("true"), do: true
  defp truthy_clear?(_), do: false

  # POST /e2e/system-config with JSON body: {"key": "...", "value": "..."}
  def set_system_config(conn, params) do
    key = Map.get(params, "key")
    value = Map.get(params, "value")

    if is_binary(key) and key != "" do
      case Zaq.System.set_config(key, value) do
        {:ok, _} ->
          json(conn, %{ok: true, key: key, value: value})

        {:error, reason} ->
          conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
      end
    else
      conn |> put_status(:bad_request) |> json(%{error: "missing key"})
    end
  end

  # POST /e2e/ai-credentials
  def create_ai_credential(conn, params) do
    case SystemContext.create_ai_provider_credential(params) do
      {:ok, credential} ->
        json(conn, %{
          ok: true,
          id: credential.id,
          name: credential.name,
          provider: credential.provider,
          endpoint: credential.endpoint
        })

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_ai_credential", details: inspect(changeset.errors)})
    end
  end

  # POST /e2e/agents
  def create_agent(conn, params) do
    alias Zaq.Agent

    case Agent.create_agent(params) do
      {:ok, agent} ->
        json(conn, %{
          ok: true,
          id: agent.id,
          name: agent.name,
          model: agent.model,
          credential_id: agent.credential_id
        })

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_agent", details: inspect(changeset.errors)})
    end
  end

  # POST /e2e/mcp-endpoints
  def create_mcp_endpoint(conn, params) do
    case MCP.create_mcp_endpoint(params) do
      {:ok, endpoint} ->
        json(conn, %{
          ok: true,
          id: endpoint.id,
          name: endpoint.name,
          status: endpoint.status
        })

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_mcp_endpoint", details: inspect(changeset.errors)})
    end
  end

  # POST /e2e/conversations — seed a conversation for the E2E admin (or user_id).
  # JSON body: title (optional), channel_type (required), channel_user_id (optional),
  # status (optional "active" | "archived"), user_id (optional integer).
  def create_conversation(conn, params) do
    channel_type = Map.get(params, "channel_type")

    if not is_binary(channel_type) or channel_type == "" do
      conn
      |> put_status(:bad_request)
      |> json(%{error: "missing or empty channel_type"})
      |> halt()
    else
      create_conversation_after_channel_ok(conn, channel_type, params)
    end
  end

  defp create_conversation_after_channel_ok(conn, channel_type, params) do
    case resolve_e2e_conversation_user_id(params) do
      {:error, :no_user} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "e2e_admin_user_not_found"})

      {:ok, user_id} ->
        insert_e2e_conversation(conn, channel_type, user_id, params)
    end
  end

  defp insert_e2e_conversation(conn, channel_type, user_id, params) do
    attrs =
      %{
        "channel_type" => channel_type,
        "user_id" => user_id,
        "channel_user_id" => Map.get(params, "channel_user_id") || "e2e_admin"
      }
      |> maybe_put_string_attr("title", Map.get(params, "title"))
      |> maybe_put_string_attr("status", Map.get(params, "status"))

    case Conversations.create_conversation(attrs) do
      {:ok, conv} ->
        json(conn, %{
          ok: true,
          id: conv.id,
          title: conv.title,
          channel_type: conv.channel_type,
          status: conv.status
        })

      {:error, changeset} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: "invalid_conversation",
          details: inspect(changeset.errors)
        })
    end
  end

  defp resolve_e2e_conversation_user_id(params) do
    case Map.get(params, "user_id") do
      id when is_integer(id) ->
        {:ok, id}

      id when is_binary(id) and id != "" ->
        case Integer.parse(id) do
          {int, _} -> {:ok, int}
          :error -> {:error, :no_user}
        end

      _ ->
        username = System.get_env("E2E_ADMIN_USERNAME", "e2e_admin")

        case Accounts.get_user_by_username(username) do
          %{id: id} -> {:ok, id}
          _ -> {:error, :no_user}
        end
    end
  end

  defp maybe_put_string_attr(map, _key, nil), do: map

  defp maybe_put_string_attr(map, key, value) when is_binary(value) and value != "" do
    Map.put(map, key, value)
  end

  defp maybe_put_string_attr(map, _key, _value), do: map

  # POST /e2e/ingestion/touch_file?path=knowledge/benefits.md
  # Bumps the mtime of a file inside tmp/e2e_documents/ so stale detection
  # fires without Playwright having to sleep for filesystem granularity.
  def touch_file(conn, params) do
    case Map.get(params, "path") do
      path when is_binary(path) and path != "" ->
        {:ok, absolute} = Reset.touch_file!(path)
        json(conn, %{ok: true, path: absolute})

      _ ->
        conn |> put_status(:bad_request) |> json(%{error: "missing path"}) |> halt()
    end
  end

  # POST /e2e/ingestion/write_file
  # Overwrites a file inside tmp/e2e_documents/ for tests that need an existing
  # disk record to become stale without exercising create-file deduplication.
  def write_file(conn, params) do
    with path when is_binary(path) and path != "" <- Map.get(params, "path"),
         content when is_binary(content) <- Map.get(params, "content") do
      {:ok, absolute} = Reset.write_file!(path, content)
      json(conn, %{ok: true, path: absolute})
    else
      _ -> conn |> put_status(:bad_request) |> json(%{error: "missing path or content"}) |> halt()
    end
  end

  # POST /e2e/bootstrap-admin — seed the initial "admin" user that satisfies
  # bootstrap_admin_pending?/1 (single insert, no password, inserted_at == updated_at).
  # After calling this, GET /bo/bootstrap-login creates a session and redirects to
  # /bo/change-password without requiring a password — matching the real first-run flow.
  def create_bootstrap_admin(conn, _params) do
    Reset.seed_bootstrap_admin!()
    json(conn, %{ok: true})
  end

  # POST /e2e/onboarding-user — seed (or replace) a user pending bootstrap
  # onboarding. Returns the credentials the spec uses to log in and drive the
  # /bo/change-password flow. Optional JSON body: {"username": ..., "password": ...}.
  def create_onboarding_user(conn, params) do
    {user, password} = Reset.seed_onboarding_user!(params)
    json(conn, %{ok: true, username: user.username, password: password})
  end

  # GET /e2e/portal/onboarding/:slug — loopback stub for
  # Zaq.UserPortal.Client.fetch_onboarding/1. Returns 503 when PortalState is
  # offline (the client treats any 5xx as :unavailable). Otherwise returns the
  # canned metadata shape the real portal produces.
  def portal_onboarding_metadata(conn, _params) do
    if PortalState.offline?() do
      conn |> put_status(503) |> json(%{"error" => "portal offline"})
    else
      json(conn, %{
        "status" => "ok",
        "message" => %{
          "message" => "Free credits activated — your ZAQ portal account is ready.",
          "offer_slug" => "free",
          "plan_status" => "enabled",
          "available" => true,
          "metadata" => %{
            "title" => "Activate your free credits",
            "body" => "To create your ZAQ account...",
            "accept_label" => "Accept & activate free credits",
            "decline_label" => "Decline — continue without free credits",
            "subtitle" => "Optional · You can skip this",
            "footnote" => "Free credits can be claimed later from the dashboard.",
            "banner_text" =>
              "Claim your $2 in free AI credits — activate your ZAQ portal account.",
            "post_accept" => %{
              "title" => "Activation email has been sent",
              "main_message" =>
                "Verify your email within 4 hours to keep using your free credits",
              "secondary_message" =>
                "You have the option to change your email address in your user account"
            }
          }
        }
      })
    end
  end

  # POST /e2e/portal/onboarding — loopback stub for Zaq.UserPortal.Client.onboard_user/1.
  #
  # Checks Zaq.E2E.PortalState for pre-registered conflicts (seed them via
  # POST /e2e/portal/conflicts before triggering the accept action in a spec).
  # Any unregistered input returns a canned success response.
  def portal_onboard(conn, params) do
    email = Map.get(params, "email")

    if is_binary(email) and PortalState.conflict_email?(email) do
      conn
      |> put_status(409)
      |> json(%{
        "error" => "email_already_registered",
        "message" => "A user with this email is already provisioned."
      })
    else
      json(conn, %{
        "status" => "ok",
        "user" => %{
          "litellm_api_key" => "sk-e2e-portal-key",
          "litellm_user_id" => "llm-user-e2e"
        }
      })
    end
  end

  # POST /e2e/portal/conflicts — seed conflict conditions before a spec step.
  # Body: {"email": "taken@example.com"}
  # Conflicts persist until POST /e2e/reset clears them.
  def register_portal_conflict(conn, params) do
    opts = maybe_put([], :email, Map.get(params, "email"))

    if opts == [] do
      conn |> put_status(:bad_request) |> json(%{error: "provide email"})
    else
      PortalState.register_conflict(opts)
      json(conn, %{ok: true, registered: Map.take(params, ["email"])})
    end
  end

  # POST /e2e/portal/offline — toggle the portal stub's offline mode.
  # Body: {"offline": true} or {"offline": false}.
  # When offline, portal_onboarding_metadata returns 503 (client treats as :unavailable).
  def set_portal_offline(conn, %{"offline" => offline}) when is_boolean(offline) do
    PortalState.set_offline(offline)
    json(conn, %{ok: true, offline: offline})
  end

  def set_portal_offline(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "provide {offline: true|false}"})
  end

  # POST /e2e/declined-portal-user — seed a user who completed bootstrap with
  # portal_consent="declined". Used for dashboard-retry scenarios (4, 5, 6).
  # Optional body: {"username": ..., "password": ..., "email": ...}
  # When "email" is omitted the user has no email (Scenario 5).
  # Returns {ok, username, password, user_id}.
  def create_declined_portal_user(conn, params) do
    {user, password} = Reset.seed_declined_portal_user!(params)
    json(conn, %{ok: true, username: user.username, password: password, user_id: user.id})
  end

  # GET /e2e/zaq-router-credential — ensures and returns the "ZAQ Router" AI
  # credential. Pass with_api_key=true for specs that need model discovery.
  def get_zaq_router_credential(conn, params) do
    case ensure_zaq_router_credential(params) do
      {:ok, credential} ->
        json(conn, %{
          found: true,
          id: credential.id,
          name: credential.name,
          provider: credential.provider,
          has_api_key: is_binary(credential.api_key) and credential.api_key != ""
        })

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{found: false, has_api_key: false, error: inspect(reason)})
    end
  end

  defp ensure_zaq_router_credential(%{"with_api_key" => value})
       when value in ["true", true] do
    Provisioner.provision_with_key(%{litellm_api_key: @zaq_router_e2e_api_key})
  end

  defp ensure_zaq_router_credential(_params), do: Provisioner.ensure_offline_credential()

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, val), do: Keyword.put(opts, key, val)

  # GET /e2e/health
  def health(conn, _params) do
    json(conn, %{
      status: "ok",
      env: "test",
      e2e: true,
      node: node()
    })
  end

  # GET /e2e/telemetry/points?metric=ingestion.*&limit=50&last_minutes=5
  def telemetry_points(conn, params) do
    points = Telemetry.list_recent_points(params)
    metric = Map.get(params, "metric", "")

    json(conn, %{
      points: Enum.map(points, &serialize_point/1),
      count: length(points),
      metric: metric
    })
  end

  # GET /e2e/logs/recent?level=error&limit=20
  def logs_recent(conn, params) do
    limit = params |> Map.get("limit", "100") |> parse_int(100)
    level = Map.get(params, "level", nil)

    opts = [limit: limit] ++ if(level, do: [level: level], else: [])
    logs = LogCollector.recent(opts)

    json(conn, %{
      logs: Enum.map(logs, &serialize_log/1),
      count: length(logs)
    })
  end

  def llm_pending(conn, %{"token" => token}) do
    json(conn, %{pending: is_pid(:global.whereis_name({__MODULE__, :held_llm, token}))})
  end

  def llm_release(conn, %{"token" => token}) do
    case :global.whereis_name({__MODULE__, :held_llm, token}) do
      pid when is_pid(pid) ->
        send(pid, :release_e2e_llm)
        json(conn, %{ok: true})

      :undefined ->
        conn |> put_status(:not_found) |> json(%{error: "no pending request"})
    end
  end

  defp hold_llm(token) do
    name = {__MODULE__, :held_llm, token}
    :yes = :global.register_name(name, self())

    try do
      receive do
        :release_e2e_llm -> :ok
      after
        60_000 -> raise "E2E LLM release timed out"
      end
    after
      :global.unregister_name(name)
    end
  end

  defp held_llm_token(%{"role" => "user", "content" => content}) when is_binary(content) do
    case Regex.run(~r/E2E_DELAYED_WEBBRIDGE \d+/, content) do
      [token] -> token
      _ -> nil
    end
  end

  defp held_llm_token(_message), do: nil

  # POST /e2e/llm/v1/chat/completions — fake OpenAI-compatible LLM endpoint.
  # Replaces the old LLMRunnerFake behaviour now that the agent pipeline uses
  # ReqLLM directly (Jido AI + ReqLLM) rather than the LLMRunnerBehaviour.
  #
  # Detects call type by system prompt content:
  #   - Retrieval prompt contains "positive_answer" → return JSON query struct
  #   - Answering prompt does not → return baseline/tuned text with source citation
  #
  # Jido AI's answering agent uses SSE streaming; retrieval uses regular JSON.
  # We detect via the "stream" field in the request body.
  def fake_llm(conn, _params) do
    messages = conn.body_params |> Map.get("messages", [])
    streaming? = conn.body_params |> Map.get("stream", false)

    system_content =
      messages |> Enum.find(%{}, &(Map.get(&1, "role") == "system")) |> Map.get("content", "")

    tool_call =
      decision_tool_call(conn.body_params, messages, system_content) ||
        search_tool_call(conn.body_params, messages)

    content = tool_call || fake_llm_content(messages, system_content)

    # Retrieval must finish to publish the pending conversation to BO. Hold the
    # answer until the browser switches chats, regardless of runner speed.
    if streaming? and is_nil(tool_call) and not retrieval_call?(system_content) do
      token = Enum.find_value(messages, &held_llm_token/1)
      if token, do: hold_llm(token)
    end

    if streaming? do
      fake_llm_stream(conn, content)
    else
      json(conn, %{
        "id" => "e2e-#{System.unique_integer([:positive])}",
        "object" => "chat.completion",
        "choices" => [
          %{
            "index" => 0,
            "message" => Map.merge(%{"role" => "assistant"}, llm_delta(content)),
            "finish_reason" => if(tool_call, do: "tool_calls", else: "stop")
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 20, "total_tokens" => 30}
      })
    end
  end

  def fake_decisions(conn, _params) do
    expected = %{
      "model" => "typesafe/jev-1.14",
      "state" => "E2E duplicate invoice",
      "questions" => put_in(@decision_questions, ["refund", "type"], "noul")
    }

    if conn.body_params == expected and
         get_req_header(conn, "authorization") == ["Bearer decision-e2e-key"] do
      json(
        conn,
        OpenAIStub.decision_response(
          %{
            "team" => %{
              "type" => "choice",
              "choice" => "billing",
              "probabilities" => %{"billing" => 0.9, "support" => 0.1}
            },
            "refund" => %{"type" => "noul", "noul" => 0.8},
            "urgency" => %{
              "type" => "score",
              "score" => 0.25,
              "probabilities" => %{"0" => 0.75, "1" => 0.25}
            }
          },
          model: "typesafe/jev-1.14"
        )
      )
    else
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{error: "unexpected_decision_fixture_request"})
    end
  end

  defp decision_tool_call(request, messages, system_content) do
    available? =
      Enum.any?(
        Map.get(request, "tools", []),
        &(get_in(&1, ["function", "name"]) == "evaluate_decisions")
      )

    current = messages |> Enum.reverse() |> Enum.take_while(&(&1["role"] != "user"))

    if String.contains?(system_content, "E2E_DECISION_FLOW") and available? and
         not Enum.any?(current, &(&1["role"] == "tool")) do
      %{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "e2e-decision-call",
            "type" => "function",
            "function" => %{
              "name" => "evaluate_decisions",
              "arguments" =>
                Jason.encode!(%{state: "E2E duplicate invoice", questions: @decision_questions})
            }
          }
        ]
      }
    end
  end

  defp decision_tool_result(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "user"))
    |> Enum.find_value(fn
      %{"role" => "tool", "content" => content} ->
        case Jason.decode(content) do
          {:ok, %{"ok" => true, "result" => %{"decisions" => answers}}} -> Jason.encode!(answers)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp search_tool_call(request, messages) do
    available? =
      Enum.any?(Map.get(request, "tools", []), fn tool ->
        get_in(tool, ["function", "name"]) == "search_knowledge_base"
      end)

    current_results = messages |> Enum.reverse() |> Enum.take_while(&(&1["role"] != "user"))

    if available? and not Enum.any?(current_results, &(&1["role"] == "tool")) do
      user = messages |> Enum.reverse() |> Enum.find(%{}, &(&1["role"] == "user"))

      query =
        user
        |> Map.get("content", "")
        |> String.split("\n\n[Input context:", parts: 2)
        |> hd()
        |> String.trim()

      %{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "e2e-search-#{System.unique_integer([:positive])}",
            "type" => "function",
            "function" => %{
              "name" => "search_knowledge_base",
              "arguments" =>
                Jason.encode!(%{
                  query: query,
                  lexical_terms: search_terms(query),
                  search_mode: "keyword",
                  max_total_results: 3
                })
            }
          }
        ]
      }
    end
  end

  defp search_terms(query) do
    filler = ~w(what do you know about can tell me please the a an is are how of in for)

    query
    |> String.split(~r/[^\p{L}\p{N}_-]+/u, trim: true)
    |> Enum.reject(&(String.downcase(&1) in filler))
    |> Enum.uniq()
  end

  defp llm_delta(content) when is_map(content), do: content
  defp llm_delta(content), do: %{"content" => content}

  defp fake_llm_content(messages, system_content) do
    user_content =
      messages
      |> Enum.reverse()
      |> Enum.find(%{}, &(Map.get(&1, "role") == "user"))
      |> Map.get("content", "")

    cond do
      String.contains?(system_content, "E2E_DECISION_FLOW") ->
        "Decision result:\n```json\n#{decision_tool_result(messages) || "missing decision tool output"}\n```"

      retrieval_call?(system_content) ->
        terms = String.split(user_content, ~r/[^\p{L}\p{N}_-]+/u, trim: true)

        """
        **Query:** #{String.trim(user_content)}
        **Lexical Terms:** #{Jason.encode!(terms)}
        **Language:** eng
        **Positive Answer:** Searching your knowledge base...
        **Negative Answer:** No relevant information found in your knowledge base.
        """

      String.contains?(system_content, "semantic_query") ->
        %{"query" => query, "lexical_terms" => terms, "languages" => languages} =
          Jason.decode!(user_content)

        Jason.encode!(
          Map.new(languages, fn language ->
            {language, %{semantic_query: query, lexical_terms: terms}}
          end)
        )

      true ->
        sources = tool_result_sources(messages) ++ extract_llm_sources(system_content)
        source = List.first(sources)
        tuned? = String.contains?(system_content, "E2E_PROMPT_VARIANT_B")

        body =
          if tuned?,
            do: "Tuned response generated from the updated prompt template.",
            else: "Baseline response generated from the default prompt template."

        if is_binary(source),
          do: "#{body} [[source:#{source}]]",
          else: "#{body} [[memory:llm-general-knowledge]]"
    end
  end

  defp tool_result_sources(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "user"))
    |> Enum.filter(&(&1["role"] == "tool"))
    |> Enum.flat_map(&search_result_sources/1)
  end

  defp search_result_sources(message) do
    case Jason.decode(message["content"] || "") do
      {:ok, %{"ok" => true, "result" => %{"chunks" => chunks}}} ->
        for %{"source" => source} <- chunks, is_binary(source), do: source

      _ ->
        []
    end
  end

  defp fake_llm_stream(conn, content) do
    id = "e2e-#{System.unique_integer([:positive])}"

    chunks = [
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => nil
          }
        ]
      }),
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [%{"index" => 0, "delta" => llm_delta(content), "finish_reason" => nil}]
      }),
      Jason.encode!(%{
        "id" => id,
        "object" => "chat.completion.chunk",
        "model" => "e2e-fake",
        "choices" => [
          %{
            "index" => 0,
            "delta" => %{},
            "finish_reason" => if(is_map(content), do: "tool_calls", else: "stop")
          }
        ]
      })
    ]

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    Enum.reduce(chunks, conn, fn chunk_json, conn ->
      {:ok, conn} = chunk(conn, "data: #{chunk_json}\n\n")
      conn
    end)
    |> then(fn conn ->
      {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
      conn
    end)
  end

  defp retrieval_call?(system_content),
    do: String.contains?(system_content, "**Positive Answer:**")

  defp extract_llm_sources(system_content) do
    ~r/"source"\s*:\s*"([^"]+)"/
    |> Regex.scan(system_content, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp serialize_point(point) do
    %{
      metric_key: point.metric_key,
      value: point.value,
      occurred_at: DateTime.to_iso8601(point.occurred_at),
      dimensions: point.dimensions,
      source: point.source,
      node: point.node
    }
  end

  defp serialize_log(entry) do
    %{
      level: entry.level,
      message: entry.message,
      timestamp: DateTime.to_iso8601(entry.timestamp)
    }
  end

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} when n > 0 -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default
end
