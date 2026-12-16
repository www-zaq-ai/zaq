defmodule Zaq.E2EPw.Baseline do
  @moduledoc """
  The state every browser journey starts from, committed once by `test/test_helper.exs` before
  the tests' sandboxes exist. The journeys run at once, so it holds only app-wide data they
  read but don't own: the embedding configuration, the indexed seed documents (and their files
  under `tmp/e2e_documents`), the retrieval and answering prompts and the dashboard's
  telemetry. A test's changes to it are rolled back with its sandbox. Anything a test owns
  (users, conversations, agents, ...) it creates in its setup: `Zaq.E2EPw.Fixtures`.

  Each run first clears what it seeds. The tests commit nothing, so the database holds nothing
  else; one that an older suite (before the sandbox) left data in stops the run: see
  `check_no_leftovers!/0`.
  """

  import Ecto.Query

  alias Zaq.Accounts.{Person, User}
  alias Zaq.Agent.{ConfiguredAgent, PromptTemplate}
  alias Zaq.Agent.MCP.Endpoint, as: MCPEndpoint
  alias Zaq.E2E.DocumentProcessorFake
  alias Zaq.E2EPw.Fixtures
  alias Zaq.Engine.Conversations.Conversation
  alias Zaq.Engine.IncomingMessageRoutingRule
  alias Zaq.Engine.Telemetry.{Point, Rollup}
  alias Zaq.Ingestion.{Chunk, Document, IngestChunkJob, IngestJob}
  alias Zaq.Repo
  alias Zaq.System.AIProviderCredential
  alias Zaq.System.Config, as: SystemConfig
  alias Zaq.SystemConfigFixtures

  @documents_root "tmp/e2e_documents"

  @seed_files [
    {"knowledge/benefits.md",
     """
     # Employee Benefits Handbook

     ZAQ offers health insurance, annual leave, and flexible working hours.
     Questions about benefits should mention the handbook and cite this document.
     """},
    {"knowledge/onboarding.md",
     """
     # New Hire Onboarding Guide

     Every new hire must complete onboarding in the first week and submit required forms.
     """},
    {"archive/retention.txt", "Retention policy documents stay available for seven years."}
  ]

  @templates [
    %{
      slug: "retrieval",
      name: "Retrieval Agent",
      description: "E2E retrieval template",
      active: true,
      body: """
      Rewrite the user question as a concise search query.
      Return JSON with keys: query, language, positive_answer, negative_answer.
      """
    },
    %{
      slug: "answering",
      name: "Answering Agent",
      description: "E2E answering template",
      active: true,
      body: """
      Answer the user question using retrieved data only.
      Keep it concise and append [[source:<exact retrieved_data.source value>]] when data is present.
      For model prior knowledge (not in retrieved_data), append [[memory:llm-general-knowledge]].

      USER QUESTION: <%= @content %>
      retrieved_data = <%= @retrieved_data %>
      """
    }
  ]

  def seed! do
    check_no_leftovers!()
    reset_documents_root!()

    Repo.delete_all(IngestChunkJob)
    # The embedding config creates the chunks table: a fresh database has none yet.
    if Chunk.table_exists?(), do: Repo.delete_all(Chunk)
    Repo.delete_all(Document)
    Repo.delete_all(IngestJob)
    Repo.delete_all(SystemConfig)
    Repo.delete_all(IncomingMessageRoutingRule)
    Repo.delete_all(ConfiguredAgent)
    Repo.delete_all(MCPEndpoint)
    Repo.all(AIProviderCredential) |> Enum.each(&Zaq.System.delete_ai_provider_credential/1)

    SystemConfigFixtures.seed_embedding_config(%{
      endpoint: System.get_env("EMBEDDING_ENDPOINT", "http://localhost:11434/v1"),
      model: System.get_env("EMBEDDING_MODEL", "bge-multilingual-gemma2"),
      dimension: String.to_integer(System.get_env("EMBEDDING_DIMENSION", "3584"))
    })

    for {relative, _body} <- @seed_files do
      :ok = DocumentProcessorFake.seed_file!(Path.join(Path.expand(@documents_root), relative))
    end

    for attrs <- @templates do
      {:ok, _} =
        case PromptTemplate.get_by_slug(attrs.slug) do
          nil -> PromptTemplate.create(attrs)
          template -> PromptTemplate.update(template, attrs)
        end
    end

    seed_telemetry!()
    # Oban is manual: the jobs the boot and this seeding enqueued would wait for a journey that
    # drains their queue. Each journey runs only its own.
    Repo.delete_all(Oban.Job)
    :ok
  end

  # Users besides the migrations' "admin", people and conversations only come from a suite that
  # committed its data (the reset and bootstrap scripts this sandboxed suite replaced).
  defp check_no_leftovers! do
    if Repo.exists?(from u in User, where: u.username != "admin") or Repo.exists?(Person) or
         Repo.exists?(Conversation) do
      raise """
      The E2E database holds data an older version of the suite committed. Reset it once:

          MIX_ENV=test E2E=1 MIX_BUILD_PATH=_build/test-e2e mix ecto.reset
      """
    end
  end

  defp reset_documents_root! do
    root = Path.expand(@documents_root)
    File.rm_rf!(root)

    for {relative, body} <- @seed_files do
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
    end
  end

  # The dashboard's QA, feedback and benchmark metrics.
  defp seed_telemetry! do
    Repo.delete_all(Point)
    Repo.delete_all(Rollup)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    rollup! = &Fixtures.rollup!(&1, &2, &3, now, %{}, &4)

    rollup!.("qa.message.count", 50.0, 50, "local")
    rollup!.("qa.answer.count", 45.0, 45, "local")
    rollup!.("qa.no_answer.count", 5.0, 5, "local")
    rollup!.("qa.answer.latency_ms", 3000.0, 10, "local")
    rollup!.("qa.answer.confidence", 0.88, 1, "local")
    rollup!.("feedback.rating", 20.0, 20, "local")
    rollup!.("feedback.negative.count", 2.0, 2, "local")
    rollup!.("qa.answer.latency_ms", 3500.0, 10, "benchmark")
    rollup!.("feedback.rating", 18.0, 18, "benchmark")
    rollup!.("feedback.negative.count", 4.0, 4, "benchmark")
  end

  @doc false
  def documents_root, do: Path.expand(@documents_root)
end
