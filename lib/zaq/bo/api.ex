defmodule Zaq.Bo.Api do
  @moduledoc """
  Back Office role boundary module used by `Zaq.NodeRouter.dispatch/1`.
  """

  @behaviour Zaq.InternalBoundaries

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.Bridge
  alias Zaq.Event
  alias Zaq.InternalBoundaries
  alias ZaqWeb.Live.BO.Communication.ChannelConfigPersistence

  @impl true
  def handle_event(%Event{} = event, :save_linked_device_connector, _context) do
    response =
      with true <- event.opts[:confidential],
           %{provider: "bo", user_id: user_id} <- event.actor,
           {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(event.actor),
           %{provider: provider, attempt_id: attempt} <- event.request,
           true <- Bridge.linked_device?(provider),
           {:ok, ^attempt} <- Ecto.UUID.cast(attempt) do
        ChannelConfigPersistence.save_linked_device(event.request, user_id)
      else
        _ -> {:error, :unauthorized}
      end

    %{event | request: nil, response: response}
  end

  def handle_event(%Event{} = event, action, _context),
    do: InternalBoundaries.default_handle_event(event, action)
end
