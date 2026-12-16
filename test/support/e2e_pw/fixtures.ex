defmodule Zaq.E2EPw.Fixtures do
  @moduledoc """
  Test data for the browser journeys, created through the app's contexts in the test's sandbox
  (imported by `Zaq.E2EPw.Case`), so it is rolled back after the test.
  """

  import Ecto.Query

  alias Zaq.Accounts
  alias Zaq.Accounts.{People, User}
  alias Zaq.Addons.FeatureStore
  alias Zaq.Agent.MCP
  alias Zaq.E2E.{ChannelHistoryFixture, FakeLLM, PromptTemplateFixture}
  alias Zaq.Engine.{ChannelConfig, Conversations, Telemetry}
  alias Zaq.Engine.Telemetry.{Point, Rollup}
  alias Zaq.Ingestion.{Chunk, Document, FTSBackend, IngestChunkJob, IngestJob}
  alias Zaq.Repo
  alias Zaq.UserPortal.Provisioner

  @password "StrongPass1!"

  def password, do: @password

  @doc "A super admin with `password/0`."
  def admin!(attrs \\ %{}) do
    username = attrs[:username] || "e2e_admin_#{System.unique_integer([:positive])}"

    {:ok, user} =
      Accounts.create_user_with_password(%{
        username: username,
        email: attrs[:email] || "#{username}@e2e.local",
        role_id: Accounts.get_role_by_name("super_admin").id,
        password: @password
      })

    user
  end

  # --- conversations -------------------------------------------------------------------------

  def conversation!(user, attrs) do
    {:ok, conversation} =
      attrs
      |> Map.new()
      |> Map.put_new(:channel_user_id, user.username)
      |> Map.put(:user_id, user.id)
      |> Conversations.create_conversation()

    conversation
  end

  @doc "A conversation whose answer cites a source that can't be previewed (`.bin`)."
  def unsupported_source_conversation!(user) do
    conversation =
      conversation!(user, %{title: "E2E Unsupported Source Conversation", channel_type: "bo"})

    {:ok, _} =
      Conversations.add_message(conversation, %{
        role: "user",
        content: "Show me unsupported source behavior"
      })

    {:ok, _} =
      Conversations.add_message(conversation, %{
        role: "assistant",
        content: "This answer references a binary source.",
        confidence_score: 0.9,
        sources: [%{"path" => "archive/evidence.bin"}]
      })

    conversation
  end

  def channel_history!, do: ChannelHistoryFixture.seed!()

  # --- AI ------------------------------------------------------------------------------------

  def ai_credential!(attrs) do
    {:ok, credential} = Zaq.System.create_ai_provider_credential(Map.new(attrs))
    credential
  end

  def agent!(attrs) do
    {:ok, agent} = Zaq.Agent.create_agent(Map.new(attrs))
    agent
  end

  def mcp_endpoint!(attrs) do
    {:ok, endpoint} = MCP.create_mcp_endpoint(Map.new(attrs))
    endpoint
  end

  @doc "The URL of `path` on `Zaq.E2E.FakeLLM`: the root, or `\"/v1\"` for OpenAI-compatible clients."
  def fake_llm_url(path \\ ""), do: FakeLLM.url() <> path

  @doc "A credential of `Zaq.E2E.FakeLLM`."
  def fake_llm_credential!(attrs \\ %{}) do
    ai_credential!(
      Map.merge(
        %{
          name: "E2E Chat Credential #{System.unique_integer([:positive])}",
          provider: "custom",
          endpoint: fake_llm_url("/v1"),
          api_key: "e2e-fake-key"
        },
        Map.new(attrs)
      )
    )
  end

  @doc "An active, streaming chat agent on `Zaq.E2E.FakeLLM` that searches the knowledge base."
  def answering_agent! do
    agent!(%{
      name: "E2E Chat Agent #{System.unique_integer([:positive])}",
      job:
        "Search the knowledge base before answering. Cite returned documents with [[source:path]].",
      credential_id: fake_llm_credential!().id,
      model: "e2e-fake",
      model_max_context_tokens: 128_000,
      enabled_tool_keys: ["answering.search_knowledge_base"],
      conversation_enabled: true,
      active: true,
      advanced_options: %{stream: true}
    })
  end

  @doc "The ZAQ Router credential, with an API key for model discovery or keyless."
  def zaq_router_credential!(opts \\ []) do
    {:ok, credential} =
      if opts[:with_api_key],
        do: Provisioner.provision_with_key(%{litellm_api_key: "e2e-zaq-router-key"}),
        else: Provisioner.ensure_offline_credential()

    credential
  end

  def zaq_router_credential, do: Zaq.System.get_ai_provider_credential_by_name("ZAQ Router")

  def system_config!(key, value) do
    {:ok, _} = Zaq.System.set_config(key, value)
    :ok
  end

  # --- prompt templates ----------------------------------------------------------------------

  defdelegate prompt_template_defaults!, to: PromptTemplateFixture, as: :seed!
  defdelegate publish_prompt_template_defaults!(body), to: PromptTemplateFixture, as: :publish!

  # --- add-ons -------------------------------------------------------------------------------

  @doc """
  Loads an add-on package. It is node-wide state (`Zaq.Addons.FeatureStore`), so only
  `async: false` modules may call this; it is cleared when the test ends.
  """
  def addon_package!(attrs) do
    :ok = FeatureStore.store(Map.new(attrs, fn {k, v} -> {to_string(k), v} end), [])
    ExUnit.Callbacks.on_exit(fn -> FeatureStore.clear() end)
  end

  # --- people --------------------------------------------------------------------------------

  @doc """
  Disabled email and Telegram connectors: administrable without provider listeners. Returns
  their ids by platform.
  """
  def people_connectors! do
    {:ok, email} = ChannelConfig.resolve_notification_smtp(enabled: false)

    {:ok, telegram} =
      ChannelConfig.upsert_by_provider("telegram", %{
        name: "E2E People Telegram",
        kind: "retrieval",
        enabled: false,
        url: "https://telegram.example.invalid",
        token: "e2e-not-a-real-token"
      })

    %{"email" => email.id, "telegram" => telegram.id}
  end

  # --- onboarding ----------------------------------------------------------------------------

  @doc """
  The first-run state: one user, `admin`, without email or password, who must change it
  (`inserted_at == updated_at`, which `GET /bo/bootstrap-login` checks).
  """
  def bootstrap_admin! do
    Repo.delete_all(User)

    Repo.insert!(%User{
      username: "admin",
      email: nil,
      role_id: Accounts.get_role_by_name("super_admin").id,
      must_change_password: true
    })
  end

  @doc """
  A user who completed bootstrap and declined the portal (`email: nil` for none), with the
  keyless ZAQ Router credential a decline scaffolds.
  """
  def declined_portal_user!(attrs \\ %{}) do
    email = attrs[:email]
    user = attrs |> Map.put_new(:username, "e2e_declined_portal") |> admin!()
    changes = [portal_consent: "declined", must_change_password: false]
    user = change!(user, if(email, do: changes, else: [email: nil] ++ changes))
    Provisioner.ensure_offline_credential()
    user
  end

  defp change!(user, changes), do: user |> Ecto.Changeset.change(changes) |> Repo.update!()

  # --- telemetry -----------------------------------------------------------------------------

  @doc """
  LLM performance rankings: six models and people over two agents, or none (`:clear`).
  Replaces the LLM telemetry (`qa.llm.*`, `qa.tokens.*`) in the test's sandbox.
  """
  def llm_performance!(mode \\ :seed) do
    for schema <- [Point, Rollup] do
      Repo.delete_all(
        from row in schema,
          where: like(row.metric_key, "qa.llm.%") or like(row.metric_key, "qa.tokens.%")
      )
    end

    if mode == :seed, do: seed_llm_performance()
    :ok
  end

  defp seed_llm_performance do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    people =
      for full_name <- [
            "Ada Lovelace",
            "Grace Hopper",
            "Katherine Johnson",
            "Margaret Hamilton",
            "Evelyn Boyd",
            "Mary Jackson"
          ] do
        {:ok, person} = People.create_person(%{"full_name" => full_name, "incomplete" => false})
        person
      end

    [
      {"alpha", 1_000.0, 1.0},
      {"bravo", 900.0, 2.0},
      {"charlie", 800.0, 3.0},
      {"delta", 700.0, 4.0},
      {"echo", 600.0, 5.0},
      {"foxtrot", 100.0, 10.0}
    ]
    |> Enum.zip(people)
    |> Enum.each(fn {{model, tokens, calls}, person} ->
      agent_id = if model in ["alpha", "bravo", "charlie"], do: 101, else: 202

      dimensions = %{
        "configured_agent_id" => agent_id,
        "configured_agent_name" =>
          if(agent_id == 101, do: "Support Agent", else: "Research Agent"),
        "llm_provider" => "openai",
        "llm_usage_attribution" => "v1",
        "model" => "e2e-#{model}",
        "person_id" => person.id
      }

      rollup!("qa.llm.call.count", calls, 1, now, dimensions)
      rollup!("qa.llm.tokens.prompt", tokens * 0.6, 1, now, dimensions)
      rollup!("qa.llm.tokens.completion", tokens * 0.4, 1, now, dimensions)
      rollup!("qa.llm.tokens.total", tokens, 1, now, dimensions)
    end)

    two_days_ago = DateTime.add(now, -2 * 86_400, :second)
    rollup!("qa.tokens.total", 300.0, 3, two_days_ago, %{"request_id" => "legacy-e2e"})
  end

  @doc false
  def rollup!(metric_key, value_sum, value_count, bucket_start, dimensions, source \\ "local") do
    Repo.insert!(%Rollup{
      metric_key: metric_key,
      bucket_start: bucket_start,
      bucket_size: "10m",
      source: source,
      dimensions: dimensions,
      dimension_key: Telemetry.dimension_key(dimensions),
      value_sum: value_sum * 1.0,
      value_count: value_count,
      value_min: value_sum * 1.0,
      value_max: value_sum * 1.0,
      last_value: value_sum * 1.0,
      last_at: bucket_start
    })
  end

  # --- ingestion -----------------------------------------------------------------------------

  @doc """
  Sets the ingested `content`'s indexing progress, which the fake processor can't produce:
  `"partial"` (two of three language chunks indexed, the third failed) or `"recovered"` (all
  three). Returns the analyzer the details show for language-neutral chunks.
  """
  def multilingual_summary!(content, phase) when phase in ["partial", "recovered"] do
    document = Repo.get_by!(Document, content: content)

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

    if FTSBackend.impl() == FTSBackend.ParadeDB, do: "default analyzer", else: "simple fallback"
  end

  defp add_multilingual_children!(job, indexed) do
    payloads = ~w(english french arabic) |> Enum.map(&%{"language" => &1}) |> Enum.with_index(1)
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
end
