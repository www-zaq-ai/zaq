defmodule ZaqWeb.Live.BO.EngineDispatch do
  @moduledoc """
  Shared Back Office helper for dispatching Engine role events.
  """

  alias Zaq.{Event, NodeRouter}

  @doc "Dispatches an Engine request with optional event metadata, such as a trusted actor."
  def dispatch(action, request \\ %{}, event_opts \\ []) do
    event_opts =
      Keyword.update(event_opts, :opts, [action: action], &Keyword.put(&1, :action, action))

    Event.new(request, :engine, event_opts)
    |> NodeRouter.dispatch()
    |> Map.get(:response)
  end
end
