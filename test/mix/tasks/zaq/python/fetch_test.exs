defmodule Mix.Tasks.Zaq.Python.FetchTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias Mix.Tasks.Zaq.Python.Fetch

  @default_repo "www-zaq-ai/crawler-ingest"

  test "bundles the required Office conversion dependencies" do
    for filename <- ~w(
          office_images.py
          office_paths.py
          office_pipeline.py
          markdown_images.py
          xlsx_tables.py
        ) do
      assert filename in Fetch.required_files()
    end
  end

  setup do
    original_http_client = Application.get_env(:zaq, :http_client)

    Application.put_env(:zaq, :http_client, Zaq.FetchPythonHTTPClientStub)
    Zaq.FetchPythonHTTPClientStub.clear_responder()

    tmp_dir =
      Path.join(System.tmp_dir!(), "zaq_fetch_python_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      Zaq.FetchPythonHTTPClientStub.clear_responder()

      if is_nil(original_http_client) do
        Application.delete_env(:zaq, :http_client)
      else
        Application.put_env(:zaq, :http_client, original_http_client)
      end

      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  test "downloads all files, writes manifest, and chmods .py files when commit is provided", %{
    tmp_dir: tmp_dir
  } do
    repo = "acme/crawler-ingest"
    sha = "abc123"
    dest = Path.join(tmp_dir, "python")

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      if String.starts_with?(url, "https://api.github.com/") do
        raise "unexpected branch resolution call: #{url}"
      end

      if String.starts_with?(url, "https://raw.githubusercontent.com/#{repo}/#{sha}/") do
        filename =
          String.replace_prefix(url, "https://raw.githubusercontent.com/#{repo}/#{sha}/", "")

        {:ok, %{status: 200, body: "# file: #{filename}\n"}}
      else
        raise "unexpected url: #{url}"
      end
    end)

    Fetch.run(["--repo", repo, "--commit", sha, "--dest", dest])

    Enum.each(Fetch.required_files(), fn filename ->
      assert File.exists?(Path.join(dest, filename))
    end)

    manifest_path = Path.join(dest, "manifest.json")
    assert File.exists?(manifest_path)

    manifest = manifest_path |> File.read!() |> Jason.decode!()

    assert manifest["repo"] == repo
    assert manifest["commit"] == sha
    assert manifest["files"] == Fetch.required_files()
    assert {:ok, _datetime, _offset} = DateTime.from_iso8601(manifest["fetched_at"])

    py_mode = File.stat!(Path.join(dest, "pdf_to_md.py")).mode
    assert (py_mode &&& 0o111) == 0o111

    requirements_mode = File.stat!(Path.join(dest, "requirements.txt")).mode
    assert (requirements_mode &&& 0o111) == 0
    assert File.read!(Path.join(dest, "requirements.txt")) == "# file: requirements.txt\n"
  end

  test "fetches the committed revision by default without resolving main", %{tmp_dir: tmp_dir} do
    sha = "priv/python/crawler-ingest.revision" |> File.read!() |> String.trim()
    dest = Path.join(tmp_dir, "python")
    raw_prefix = "https://raw.githubusercontent.com/#{@default_repo}/#{sha}/"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      if String.starts_with?(url, raw_prefix) do
        {:ok, %{status: 200, body: "ok\n"}}
      else
        raise "unexpected url: #{url}"
      end
    end)

    Fetch.run(["--dest", dest])

    manifest = dest |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    assert manifest["repo"] == @default_repo
    assert manifest["commit"] == sha
    assert File.read!(Path.join(dest, "requirements.txt")) == "ok\n"
  end

  test "resolves an explicit branch", %{tmp_dir: tmp_dir} do
    sha = "mainsha123"
    dest = Path.join(tmp_dir, "python")
    branch_url = "https://api.github.com/repos/#{@default_repo}/commits/main"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, opts ->
      send(self(), {:http_get, url, opts})

      cond do
        url == branch_url ->
          assert Keyword.get(opts, :headers) == [{"User-Agent", "Mix Task"}]
          {:ok, %{status: 200, body: %{"sha" => sha}}}

        String.starts_with?(url, "https://raw.githubusercontent.com/#{@default_repo}/#{sha}/") ->
          {:ok, %{status: 200, body: "ok\n"}}

        true ->
          raise "unexpected url: #{url}"
      end
    end)

    Fetch.run(["--branch", "main", "--dest", dest])

    assert_received {:http_get, ^branch_url, _opts}
    manifest = dest |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    assert manifest["commit"] == sha
  end

  test "raises when branch does not exist", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    branch = "does-not-exist"
    dest = Path.join(tmp_dir, "python")
    branch_url = "https://api.github.com/repos/#{repo}/commits/#{branch}"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      if url == branch_url do
        {:ok, %{status: 404, body: %{"message" => "Not Found"}}}
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "Branch '#{branch}' not found in repository '#{repo}'", fn ->
      Fetch.run(["--repo", repo, "--branch", branch, "--dest", dest])
    end
  end

  test "raises when resolving branch sha returns transport error", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    branch = "main"
    dest = Path.join(tmp_dir, "python")
    branch_url = "https://api.github.com/repos/#{repo}/commits/#{branch}"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      if url == branch_url do
        {:error, :econnrefused}
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "Failed to resolve branch SHA: :econnrefused", fn ->
      Fetch.run(["--repo", repo, "--branch", branch, "--dest", dest])
    end
  end

  test "raises when branch resolution returns no sha", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    branch = "main"
    dest = Path.join(tmp_dir, "python")
    branch_url = "https://api.github.com/repos/#{repo}/commits/#{branch}"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, opts ->
      assert url == branch_url
      assert Keyword.get(opts, :headers) == [{"User-Agent", "Mix Task"}]
      send(self(), :branch_lookup)
      {:ok, %{status: 200, body: %{"sha" => nil}}}
    end)

    assert_raise Mix.Error, "Could not resolve commit SHA for the given reference.", fn ->
      Fetch.run(["--repo", repo, "--branch", branch, "--dest", dest])
    end

    assert_received :branch_lookup
    refute File.exists?(dest)
  end

  test "fetches through the default Req client", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    sha = "abc123"
    dest = Path.join(tmp_dir, "python")
    stub_name = {__MODULE__, :default_req_fetch}
    previous_req_options = Application.fetch_env(:req, :default_options)

    on_exit(fn ->
      case previous_req_options do
        {:ok, options} -> Application.put_env(:req, :default_options, options)
        :error -> Application.delete_env(:req, :default_options)
      end
    end)

    Application.delete_env(:zaq, :http_client)
    Req.default_options(plug: {Req.Test, stub_name}, retry: false)

    Req.Test.stub(stub_name, fn conn ->
      assert conn.host == "raw.githubusercontent.com"
      prefix = "/#{repo}/#{sha}/"
      assert String.starts_with?(conn.request_path, prefix)
      filename = String.replace_prefix(conn.request_path, prefix, "")
      assert filename in Fetch.required_files()
      Plug.Conn.send_resp(conn, 200, "# file: #{filename}\n")
    end)

    Fetch.run(["--repo", repo, "--commit", sha, "--dest", dest])

    manifest = dest |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
    assert manifest["repo"] == repo
    assert manifest["commit"] == sha
    assert manifest["files"] == Fetch.required_files()

    Enum.each(Fetch.required_files(), fn filename ->
      assert File.read!(Path.join(dest, filename)) == "# file: #{filename}\n"
    end)
  end

  test "raises on unexpected branch resolution response", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    branch = "main"
    dest = Path.join(tmp_dir, "python")
    branch_url = "https://api.github.com/repos/#{repo}/commits/#{branch}"

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      if url == branch_url do
        {:ok, %{status: 500, body: %{"message" => "boom"}}}
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "Unexpected response from GitHub API when resolving branch", fn ->
      Fetch.run(["--repo", repo, "--branch", branch, "--dest", dest])
    end
  end

  test "raises when a required file is missing at the selected commit", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    sha = "abc123"
    dest = Path.join(tmp_dir, "python")

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      expected_prefix = "https://raw.githubusercontent.com/#{repo}/#{sha}/"

      if String.starts_with?(url, expected_prefix) do
        filename = String.replace_prefix(url, expected_prefix, "")

        if filename == "pdf_to_md.py" do
          {:ok, %{status: 404, body: "not found"}}
        else
          {:ok, %{status: 200, body: "ok\n"}}
        end
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "File 'pdf_to_md.py' not found at commit #{sha}", fn ->
      Fetch.run(["--repo", repo, "--commit", sha, "--dest", dest])
    end
  end

  test "raises when downloading a file fails with transport error", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    sha = "abc123"
    dest = Path.join(tmp_dir, "python")

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      expected_prefix = "https://raw.githubusercontent.com/#{repo}/#{sha}/"

      if String.starts_with?(url, expected_prefix) do
        filename = String.replace_prefix(url, expected_prefix, "")

        if filename == "pdf_to_md.py" do
          {:error, :timeout}
        else
          {:ok, %{status: 200, body: "ok\n"}}
        end
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "Failed to download pdf_to_md.py: :timeout", fn ->
      Fetch.run(["--repo", repo, "--commit", sha, "--dest", dest])
    end
  end

  test "raises on unexpected response while downloading a file", %{tmp_dir: tmp_dir} do
    repo = "acme/crawler-ingest"
    sha = "abc123"
    dest = Path.join(tmp_dir, "python")

    Zaq.FetchPythonHTTPClientStub.put_responder(fn url, _opts ->
      expected_prefix = "https://raw.githubusercontent.com/#{repo}/#{sha}/"

      if String.starts_with?(url, expected_prefix) do
        filename = String.replace_prefix(url, expected_prefix, "")

        if filename == "clean_md.py" do
          {:ok, %{status: 500, body: "server error"}}
        else
          {:ok, %{status: 200, body: "ok\n"}}
        end
      else
        raise "unexpected url: #{url}"
      end
    end)

    assert_raise Mix.Error, "Unexpected response when downloading clean_md.py", fn ->
      Fetch.run(["--repo", repo, "--commit", sha, "--dest", dest])
    end
  end
end
