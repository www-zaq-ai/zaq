defmodule Zaq.Engine.Actions.ConfirmLinkedDevice do
  @moduledoc """
  Commits a confirmed connector and credentials together. The adapter calls
  start only after it has written the remaining records to the profile.
  """

  use Jido.Action,
    name: "confirm_linked_device",
    description: "Save a confirmed linked device or authorize its activation",
    schema: Zoi.object(%{request: Zoi.any()}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.Bridge
  alias Zaq.Engine.Connect.LinkedDeviceCredentials

  @impl true
  def run(%{request: request}, %{
        actor: %{provider: "bo", user_id: user_id} = actor,
        confidential: true,
        device: %{provider: provider, attempt_id: attempt}
      })
      when is_integer(user_id) and is_binary(provider) and is_binary(attempt) do
    with {:ok, ^attempt} <- Ecto.UUID.cast(attempt),
         true <- Bridge.linked_device?(provider),
         {:ok, %{role: %{name: "super_admin"}}} <- BOActor.current_user(actor) do
      {:ok, %{result: LinkedDeviceCredentials.confirm(request, provider, attempt, user_id)}}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def run(_, _), do: {:error, :unauthorized}
end
