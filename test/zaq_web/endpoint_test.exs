defmodule ZaqWeb.EndpointTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest

  @endpoint ZaqWeb.Endpoint

  test "serves the fingerprinted favicon from the static root" do
    static_root = Path.join(:code.priv_dir(:zaq), "static")
    favicon = File.read!(Path.join(static_root, "favicon.ico"))
    fingerprint = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    filename = "favicon-#{fingerprint}.ico"
    fingerprinted_path = Path.join(static_root, filename)

    File.write!(fingerprinted_path, favicon, [:binary, :exclusive])
    on_exit(fn -> File.rm!(fingerprinted_path) end)

    conn = get(build_conn(), "/#{filename}?vsn=d")

    assert response(conn, 200) == favicon
  end
end
