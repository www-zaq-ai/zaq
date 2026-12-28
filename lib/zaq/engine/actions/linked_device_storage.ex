defmodule Zaq.Engine.Actions.LinkedDeviceStorage do
  @moduledoc "Handles private storage requests from an authorized linked-device listener."

  use Jido.Action,
    name: "linked_device_storage",
    description: "Access one linked device's credential record",
    schema: Zoi.object(%{request: Zoi.any()}),
    output_schema: Zoi.object(%{result: Zoi.any()})

  alias Jido.Chat.Storage.Request
  alias Zaq.Engine.Connect.LinkedDeviceCredentials
  alias Zaq.Engine.Connect.LinkedDeviceCredentials.Binding

  @impl Jido.Action
  def run(
        %{request: %Request{version: 1, binding: binding, request: request}},
        %{confidential: true, device: %{provider: provider} = device}
      )
      when is_binary(provider) or is_atom(provider) do
    {:ok, %{result: dispatch(device, binding, request)}}
  end

  def run(_, _), do: {:error, :unauthorized}

  defp dispatch(%{id: id, provider: provider} = device, nil, %{op: :bind}) when is_integer(id) do
    with {:ok, binding} <-
           LinkedDeviceCredentials.binding_for(%{id: id, provider: to_string(provider)}),
         true <- Map.get(device, :device_binding, binding) == binding || {:error, :unauthorized} do
      {:ok, binding}
    end
  end

  defp dispatch(device, %Binding{} = binding, %{op: op} = request) when op != :bind do
    if binding.provider == to_string(device.provider) and authorized?(device, binding),
      do: LinkedDeviceCredentials.execute(binding.connector_id, binding, request),
      else: {:error, :unauthorized}
  end

  defp dispatch(_, _, _), do: {:error, :unauthorized}

  defp authorized?(%{id: id} = device, %Binding{connector_id: id} = binding),
    do: Map.get(device, :device_binding, binding) == binding

  defp authorized?(%{attempt_id: attempt}, %Binding{attempt_id: attempt}) when is_binary(attempt),
    do: true

  defp authorized?(_, _), do: false
end
