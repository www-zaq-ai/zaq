defmodule Zaq.ExtensionGateway.ControlledHttp do
  @moduledoc false

  def init(parent), do: parent

  def call(%Plug.Conn{request_path: "/inspect-authorization"} = conn, parent) do
    send(parent, {:http_authorization, Plug.Conn.get_req_header(conn, "authorization")})

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(200, ~s({"ok":true}))
  end

  def call(%Plug.Conn{request_path: "/license-get-fixture"} = conn, parent) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    send(parent, {:license_get_request, body})

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(
      200,
      Jason.encode!(%{
        response: String.duplicate("c", 16_384),
        artifact: String.duplicate("a", 32_768)
      })
    )
  end

  def call(conn, parent) do
    send(parent, {:http_waiting, self()})

    receive do
      :release ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, ~s({"private":"response-marker"}))
    after
      10_000 -> Plug.Conn.resp(conn, 504, "timeout")
    end
  end
end
