defmodule ZaqWeb.Live.BO.AI.FilePreviewLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Ingestion.Document
  alias ZaqWeb.Helpers.DateFormat
  alias ZaqWeb.Live.BO.AI.FilePreviewLive

  setup %{conn: conn} do
    user = user_fixture(%{username: "file_preview_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    conn = init_test_session(conn, %{user_id: user.id})

    tmp_dir =
      Path.join(System.tmp_dir!(), "zaq_file_preview_live_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    original_storage_env = Application.get_env(:zaq, Zaq.Storage)
    Application.put_env(:zaq, Zaq.Storage, base_path: tmp_dir, volumes: %{})

    on_exit(fn ->
      Application.put_env(:zaq, Zaq.Storage, original_storage_env || [])
      File.rm_rf!(tmp_dir)
    end)

    {:ok, conn: conn, tmp_dir: tmp_dir}
  end

  describe "file preview branches" do
    test "shows not found state for missing files", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/bo/preview/missing.md")

      assert has_element?(view, "p", "File not found")
      assert has_element?(view, "p", "missing.md")
    end

    test "redirects authenticated users without read access to a private file", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      source = "restricted/private-preview.md"
      source_path = Path.join(tmp_dir, source)
      File.mkdir_p!(Path.dirname(source_path))
      File.write!(source_path, "# Confidential preview")

      assert {:ok, _document} =
               Document.create(%{
                 source: source,
                 content: "Confidential preview"
               })

      assert {:error,
              {:live_redirect,
               %{
                 to: "/bo/ingestion",
                 flash: %{"error" => "You do not have access to this file."}
               }}} = live(conn, "/bo/preview/#{source}")
    end

    test "renders markdown files as HTML", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "doc.md"), "# Rendered heading\n\nBody")

      {:ok, view, _html} = live(conn, "/bo/preview/doc.md")

      assert has_element?(view, "span", "md")
      assert has_element?(view, "span", "rendered")
      assert has_element?(view, ".md-content h1", "Rendered heading")
    end

    test "escapes unsafe HTML in markdown content", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "unsafe.md"), "# Safe\n\n<script>alert(1)</script>")

      {:ok, view, _html} = live(conn, "/bo/preview/unsafe.md")

      assert has_element?(view, ".md-content h1", "Safe")
      refute has_element?(view, ".md-content script")
    end

    test "renders plain text files in pre block", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "notes.txt"), "hello plain text")

      {:ok, view, _html} = live(conn, "/bo/preview/notes.txt")

      assert has_element?(view, "span", "plain text")
      assert has_element?(view, "pre", "hello plain text")
    end

    test "renders image preview branch", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "pixel.png"), <<137, 80, 78, 71, 13, 10, 26, 10>>)

      {:ok, view, _html} = live(conn, "/bo/preview/pixel.png")

      assert has_element?(view, "span", "image")
      assert has_element?(view, "img[src='/bo/files/pixel.png'][alt='pixel.png']")
    end

    test "renders pdf preview branch", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "sample.pdf"), "%PDF-1.4\n%test")

      {:ok, view, _html} = live(conn, "/bo/preview/sample.pdf")

      assert has_element?(view, "span", "document")
      assert has_element?(view, "iframe[src='/bo/files/sample.pdf'][title='sample.pdf']")
    end

    test "renders binary fallback branch", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "archive.bin"), <<0, 1, 2, 3, 4>>)

      {:ok, view, _html} = live(conn, "/bo/preview/archive.bin")

      assert has_element?(view, "p", "Preview not available")
      assert has_element?(view, "a[download='archive.bin'][href='/bo/files/archive.bin']")
    end

    test "renders binary fallback for docx when Python is unavailable", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      original_runner = Application.get_env(:zaq, Zaq.Ingestion.Python.Runner)

      Application.put_env(:zaq, Zaq.Ingestion.Python.Runner,
        scripts_dir: Path.join(tmp_dir, "missing")
      )

      on_exit(fn ->
        Application.put_env(:zaq, Zaq.Ingestion.Python.Runner, original_runner || [])
      end)

      unique = "doc-#{System.unique_integer([:positive])}"
      docx_path = Path.join(tmp_dir, "#{unique}.docx")
      File.write!(docx_path, <<80, 75, 3, 4, 0, 0>>)

      {:ok, view, _html} = live(conn, "/bo/preview/#{unique}.docx")

      assert has_element?(view, "p", "Preview not available")
      assert has_element?(view, "a[download='#{unique}.docx']")

      leftovers =
        Path.wildcard(Path.join(System.tmp_dir!(), "#{unique}-*.md"))

      assert leftovers == []
    end

    test "renders binary fallback for xlsx when Python is unavailable", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      original_runner = Application.get_env(:zaq, Zaq.Ingestion.Python.Runner)

      Application.put_env(:zaq, Zaq.Ingestion.Python.Runner,
        scripts_dir: Path.join(tmp_dir, "missing")
      )

      on_exit(fn ->
        Application.put_env(:zaq, Zaq.Ingestion.Python.Runner, original_runner || [])
      end)

      unique = "data-#{System.unique_integer([:positive])}"
      xlsx_path = Path.join(tmp_dir, "#{unique}.xlsx")
      File.write!(xlsx_path, <<80, 75, 3, 4, 0, 0>>)

      {:ok, view, _html} = live(conn, "/bo/preview/#{unique}.xlsx")

      assert has_element?(view, "p", "Preview not available")
      assert has_element?(view, "a[download='#{unique}.xlsx']")

      leftovers =
        Path.wildcard(Path.join(System.tmp_dir!(), "#{unique}-*.md"))

      assert leftovers == []
    end

    test "renders binary fallback for xls when Python is unavailable", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      original_runner = Application.fetch_env(:zaq, Zaq.Ingestion.Python.Runner)
      missing_scripts = Path.join(tmp_dir, "missing")
      refute File.exists?(missing_scripts)

      Application.put_env(:zaq, Zaq.Ingestion.Python.Runner, scripts_dir: missing_scripts)

      on_exit(fn ->
        case original_runner do
          {:ok, config} -> Application.put_env(:zaq, Zaq.Ingestion.Python.Runner, config)
          :error -> Application.delete_env(:zaq, Zaq.Ingestion.Python.Runner)
        end
      end)

      File.write!(Path.join(tmp_dir, "sheet.xls"), <<0xD0, 0xCF, 0x11, 0xE0>>)

      {:ok, view, _html} = live(conn, "/bo/preview/sheet.xls")

      assert has_element?(view, "p", "Preview not available")
      assert has_element?(view, "a[download='sheet.xls']")
    end

    test "renders plain text for .txt files", %{conn: conn, tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "readme.txt"), "just text")

      {:ok, view, _html} = live(conn, "/bo/preview/readme.txt")

      assert has_element?(view, "span", "plain text")
      assert has_element?(view, "pre", "just text")
    end
  end

  describe "helper functions" do
    test "format_size/1 covers nil, bytes, KB, and MB" do
      assert FilePreviewLive.format_size(nil) == "—"
      assert FilePreviewLive.format_size(512) == "512 B"
      assert FilePreviewLive.format_size(2048) == "2.0 KB"
      assert FilePreviewLive.format_size(2_097_152) == "2.0 MB"
    end

    test "format_datetime/1 covers nil and datetime formatting" do
      assert DateFormat.format_datetime(nil) == "—"

      assert DateFormat.format_datetime(~U[2025-01-02 03:04:00Z]) ==
               "2025-01-02 03:04"
    end
  end
end
