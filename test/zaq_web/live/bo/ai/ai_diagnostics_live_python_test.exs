defmodule ZaqWeb.Live.BO.AI.AIDiagnosticsLivePythonTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Ingestion.Python.Runner

  setup %{conn: conn} do
    user = user_fixture(%{username: "ai_diag_python_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    conn = init_test_session(conn, %{user_id: user.id})

    scripts_dir =
      Path.join(System.tmp_dir!(), "zaq-ai-diagnostics-#{System.unique_integer([:positive])}")

    original_config = Application.fetch_env(:zaq, Runner)

    runner_config =
      case original_config do
        {:ok, config} when is_list(config) -> config
        _ -> []
      end

    Application.put_env(
      :zaq,
      Runner,
      Keyword.put(runner_config, :scripts_dir, scripts_dir)
    )

    on_exit(fn ->
      case original_config do
        :error ->
          Application.delete_env(:zaq, Runner)

        {:ok, config} ->
          Application.put_env(:zaq, Runner, config)
      end

      File.rm_rf!(scripts_dir)
    end)

    %{conn: conn, scripts_dir: scripts_dir}
  end

  test "image-to-text diagnostic reports connected when Python ping succeeds", %{
    conn: conn,
    scripts_dir: scripts_dir
  } do
    File.mkdir_p!(scripts_dir)
    write_python_script(scripts_dir, "import sys\nsys.exit(0)\n")

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    view
    |> element("button[phx-click='test_image_to_text']")
    |> render_click()

    assert has_element?(view, "span", "connected")
    refute render(view) =~ "✗ error"
  end

  test "image-to-text diagnostic displays Python ping failure", %{
    conn: conn,
    scripts_dir: scripts_dir
  } do
    File.mkdir_p!(scripts_dir)
    write_python_script(scripts_dir, "print('PING_FAILED')\nimport sys\nsys.exit(17)\n")

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    view
    |> element("button[phx-click='test_image_to_text']")
    |> render_click()

    assert has_element?(view, "span", "✗ error")
    assert render(view) =~ "PING_FAILED"
  end

  test "PDF diagnostic reports missing Python scripts", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    render_hook(view, "test_pdf_pipeline", %{})

    assert render(view) =~ "Scripts not found. Run: mix zaq.python.fetch"
  end

  test "PDF diagnostic reports installed Python as available", %{
    conn: conn,
    scripts_dir: scripts_dir
  } do
    File.mkdir_p!(scripts_dir)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    assert render(view) =~ "not tested"

    render_hook(view, "test_pdf_pipeline", %{})

    assert render(view) =~ "available"
  end

  test "PDF diagnostic reports a failed Python probe and escapes its output", %{
    conn: conn,
    scripts_dir: scripts_dir
  } do
    python_path = Path.join([scripts_dir, ".venv", "bin", "python3"])
    File.mkdir_p!(Path.dirname(python_path))

    File.write!(
      python_path,
      "#!/bin/sh\n[ \"$1\" = \"--version\" ] || exit 2\nprintf 'PDF probe <failed>\\n' >&2\nexit 17\n"
    )

    File.chmod!(python_path, 0o755)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    pdf_python_row_html =
      element(view, "div.flex.justify-between.items-center.gap-2", "PDF Python")
      |> render()

    assert normalized_text(pdf_python_row_html) =~ "not tested"

    File.cd!(scripts_dir, fn ->
      render_hook(view, "test_pdf_pipeline", %{})
    end)

    pdf_python_row_html =
      element(view, "div.flex.justify-between.items-center.gap-2", "PDF Python")
      |> render()

    assert normalized_text(pdf_python_row_html) =~ "Python unavailable: PDF probe <failed>"
    assert pdf_python_row_html =~ "Python unavailable: PDF probe &lt;failed&gt;"
    refute pdf_python_row_html =~ "PDF probe <failed>"
  end

  test "PDF diagnostic reports an Erlang error when Python cannot be launched", %{
    conn: conn,
    scripts_dir: scripts_dir
  } do
    python_path = Path.join([scripts_dir, ".venv", "bin", "python3"])
    File.mkdir_p!(Path.dirname(python_path))
    File.write!(python_path, "#!/bin/sh\nexit 0\n")
    File.chmod!(python_path, 0o644)

    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")

    pdf_python_row_html =
      element(view, "div.flex.justify-between.items-center.gap-2", "PDF Python")
      |> render()

    assert normalized_text(pdf_python_row_html) =~ "not tested"

    File.cd!(scripts_dir, fn ->
      render_hook(view, "test_pdf_pipeline", %{})
    end)

    pdf_python_row_html =
      element(view, "div.flex.justify-between.items-center.gap-2", "PDF Python")
      |> render()

    assert normalized_text(pdf_python_row_html) =~ "Erlang error: :eacces"
    refute pdf_python_row_html =~ scripts_dir
    refute pdf_python_row_html =~ "stacktrace"
  end

  defp write_python_script(scripts_dir, contents) do
    path = Path.join(scripts_dir, "image_to_text.py")
    File.write!(path, contents)
  end

  defp normalized_text(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end
end
