defmodule Zaq.E2E.Sandbox do
  @moduledoc """
  Gives the browser journeys' server processes their test's sandbox (`E2E=1` only, where
  `config :zaq, :sql_sandbox` is set).

  Each test's browser context sends `Phoenix.Ecto.SQL.Sandbox.metadata_for/2` of the test as
  its user agent (`Zaq.E2EPw.Case`). This plug (in the endpoint, for every request) and
  `on_mount/4` (every LiveView) call `allow/3` with it, which lets the process use the test's
  database connection and its `Req.Test` stubs, and adopts the process for the test's trace
  (its log lines and spans).
  """

  @behaviour Plug

  import Phoenix.LiveView, only: [connected?: 1, get_connect_info: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Playwright.Test.ServerTrace

  # The HTTP clients the journeys stub per test with `Req.Test`.
  @req_test_stubs [Zaq.UserPortal.Client]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case Plug.Conn.get_req_header(conn, "user-agent") do
      ["BeamMetadata " <> _ = metadata] ->
        # Traps exits, so a request the browser aborts still checks its connection in cleanly.
        Phoenix.Ecto.SQL.Sandbox.allow(metadata, __MODULE__)
        # A process is allowed for one test only: don't let keep-alive hand this connection's
        # process to the next test (request contexts pool their connections across tests).
        Plug.Conn.put_resp_header(conn, "connection", "close")

      _other ->
        conn
    end
  end

  @doc "`Phoenix.Ecto.SQL.Sandbox`'s `:sandbox` callback, called in the process to allow."
  def allow(repo, owner, pid) do
    Sandbox.allow(repo, owner, pid)
    Enum.each(@req_test_stubs, &Req.Test.allow(&1, owner, pid))
    ServerTrace.adopt(owner)
  end

  def on_mount(:default, _params, _session, socket) do
    # The disconnected render ran in the request's process, which the plug allowed. A LiveView
    # doesn't trap exits: it would get the exits of the ports it runs.
    if connected?(socket) do
      socket
      |> get_connect_info(:user_agent)
      |> Phoenix.Ecto.SQL.Sandbox.decode_metadata()
      |> Phoenix.Ecto.SQL.Sandbox.allow(__MODULE__)
    end

    {:cont, socket}
  end
end
