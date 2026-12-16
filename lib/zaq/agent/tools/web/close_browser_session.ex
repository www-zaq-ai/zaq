defmodule Zaq.Agent.Tools.Web.CloseBrowserSession do
  @moduledoc """
  Internal lifecycle callback that closes one registered browser incarnation.
  """

  use Jido.Action,
    name: "close_browser_session",
    description: "Close a registered local browser session",
    schema: Zoi.object(%{binary: Zoi.string(), name: Zoi.string(), socket_dir: Zoi.string()})

  alias Zaq.Event
  alias Zaq.System.Command

  @close_timeout_ms 7_000

  @doc "Builds the confidential cleanup event targeting the session's Agent node."
  def event(session, target \\ node()) do
    Event.new(session, :agent,
      target_node: target,
      opts: [action: :close_browser_session, confidential: true]
    )
  end

  @impl true
  def run(%{socket_dir: dir} = session, _context) do
    if File.dir?(dir), do: close(session), else: {:ok, %{output: ""}}
  end

  defp close(session) do
    # Plain close can start a daemon. This directory contains only this incarnation's sockets.
    with {:ok, output} <-
           Command.run(session.binary, ["close", "--all", "--session", session.name],
             env: environment(session),
             timeout_ms: @close_timeout_ms,
             log_label: "agent-browser"
           ),
         {:ok, _} <- File.rm_rf(session.socket_dir) do
      {:ok, %{output: output}}
    else
      _ -> {:error, :browser_cleanup_incomplete}
    end
  end

  @doc "Selects the private agent-browser socket directory for a CLI invocation."
  def environment(%{socket_dir: dir}),
    do: [{"AGENT_BROWSER_SOCKET_DIR", dir}, {"AGENT_BROWSER_NAMESPACE", ""}]
end
