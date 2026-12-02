defmodule ZaqWeb.Live.BO.AI.AIDiagnosticsLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Agent.PromptTemplate
  alias Zaq.Embedding.Client, as: EmbeddingClient
  alias Zaq.Repo

  setup %{conn: conn} do
    user = user_fixture(%{username: "ai_diag_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    conn = init_test_session(conn, %{user_id: user.id})

    %{conn: conn}
  end

  test "renders diagnostics page with expected elements", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    refute has_element?(view, "button[phx-click='test_llm']")
    refute render(view) =~ "LLM Model"
    assert has_element?(view, "button[phx-click='test_embedding']")
    assert has_element?(view, "a[href='/bo/prompt-templates']")
  end

  test "database errors in diagnostics queries render as empty and unavailable data", %{
    conn: conn
  } do
    slug = "diagnostics-#{System.unique_integer([:positive])}"

    assert {:ok, _template} =
             PromptTemplate.create(%{slug: slug, name: "Diagnostics", body: "Test prompt"})

    {:ok, _view, html} = live(conn, ~p"/bo/ai-diagnostics")
    assert html =~ slug

    shadow_diagnostics_reads()

    prompt_template_error = assert_raise Postgrex.Error, fn -> PromptTemplate.list() end
    assert prompt_template_error.postgres.code == :division_by_zero

    document_count_error =
      assert_raise Postgrex.Error, fn -> Repo.aggregate(Zaq.Ingestion.Document, :count) end

    assert document_count_error.postgres.code == :division_by_zero

    chunk_count_error =
      assert_raise Postgrex.Error, fn -> Repo.aggregate(Zaq.Ingestion.Chunk, :count) end

    assert chunk_count_error.postgres.code == :division_by_zero
    assert Repo.query!("SELECT 1").rows == [[1]]

    {:ok, view, _remounted_html} = live(conn, ~p"/bo/ai-diagnostics")
    assert has_element?(view, "p", "No Templates Found")
    refute render(view) =~ slug

    knowledge_base_card =
      view
      |> element(".grid.grid-cols-3.gap-4.mb-8 > div:last-child")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    assert knowledge_base_card =~ "— docs"
    assert knowledge_base_card =~ "— chunks"
  end

  test "test_token_estimator handler assigns a result without error", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    # The button was removed from the template but the handler must still work
    assert render_hook(view, "test_token_estimator", %{})
  end

  test "test_embedding handles API errors", %{conn: conn} do
    Req.Test.stub(EmbeddingClient, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, Jason.encode!(%{"error" => "unauthorized"}))
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    view
    |> element("button[phx-click='test_embedding']")
    |> render_click()

    assert_diagnostic_error(view, "401")
  end

  test "test_embedding handles client exceptions", %{conn: conn} do
    Req.Test.stub(EmbeddingClient, fn _conn ->
      raise "embedding crash"
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    view
    |> element("button[phx-click='test_embedding']")
    |> render_click()

    assert_diagnostic_error(view, "embedding crash")
  end

  test "test_embedding shows connected status on success", %{conn: conn} do
    Req.Test.stub(EmbeddingClient, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{"data" => [%{"embedding" => [0.1, 0.2, 0.3]}]})
      )
    end)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    view
    |> element("button[phx-click='test_embedding']")
    |> render_click()

    assert has_element?(view, "span", "connected")
  end

  defp assert_diagnostic_error(view, message_fragment) do
    assert has_element?(view, "span", "✗ error")

    if message_fragment do
      assert render(view) =~ message_fragment
    end
  end

  defp shadow_diagnostics_reads do
    Repo.query!("SET LOCAL search_path = pg_catalog, pg_temp, public")

    Repo.query!("""
    CREATE TEMP VIEW prompt_templates AS
    SELECT public.prompt_templates.*
    FROM public.prompt_templates
    WHERE 1 / 0 = 0
    """)

    Repo.query!("CREATE TEMP VIEW documents AS SELECT 1 AS id WHERE 1 / 0 = 0")
    Repo.query!("CREATE TEMP VIEW chunks AS SELECT 1 AS id WHERE 1 / 0 = 0")
  end
end
