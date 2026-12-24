defmodule ZaqWeb.Components.ExtensionUI.Client do
  @moduledoc """
  Dispatches actor-bound UI operations through the confidential Engine event.
  Only locally rejected render attempts are retried.
  """

  alias Zaq.Event
  alias Zaq.NodeRouter

  @doc "Sends a trusted host request; an optional server selects an isolated runtime."
  def request(request, actor, server, view_pid \\ nil)

  def request(%{operation: :render} = request, actor, server, view_pid),
    do: render(request, actor, options(server, view_pid), [20, 40, 80, 160])

  def request(request, actor, server, view_pid),
    do: dispatch(request, actor, options(server, view_pid))

  defp render(request, actor, opts, delays) do
    case {dispatch(request, actor, opts), delays} do
      {{:error, :busy}, [delay | remaining]} ->
        Process.sleep(delay)
        render(request, actor, opts, remaining)

      {result, _remaining} ->
        result
    end
  end

  defp options(server, view_pid) do
    opts = [action: :extension_ui, confidential: true, view_pid: view_pid]
    if server, do: Keyword.put(opts, :server, server), else: opts
  end

  defp dispatch(request, actor, opts) do
    request
    |> Event.new(:engine, actor: actor, opts: opts)
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end
end
