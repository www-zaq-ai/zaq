defmodule ZaqWeb.Live.BO.EngineDispatch do
  @moduledoc """
  Shared Back Office helper for dispatching Engine role events.
  """

  alias Zaq.{Event, NodeRouter}

  def dispatch(action, request \\ %{}, event_options \\ []) do
    opts = Keyword.put(Keyword.take(event_options, [:confidential]), :action, action)

    Event.new(request, :engine, actor: event_options[:actor], opts: opts)
    |> NodeRouter.dispatch()
    |> Map.get(:response)
  end
end
