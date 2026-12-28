defmodule ZaqWeb.Live.BO.ExtensionLicensing do
  @moduledoc """
  Mounts Gateway licensing contributions for the paired Add-ons and Dashboard
  rollout. A mounted page uses one licensing path for its lifetime.
  """

  import Phoenix.Component
  import Phoenix.LiveView, only: [put_private: 3, send_update: 2]

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiArgument, UiValue}
  alias ZaqWeb.Components.ExtensionUI.{Client, Host, Placements}

  @provider "gateway.licensing"

  @doc "Chooses local placement feedback independently of which contributions the catalog offers."
  def fallback(%{status: :unconfigured}, _access), do: :basic
  def fallback(_health, :restricted), do: :restricted
  def fallback(%{status: :checking}, _access), do: :checking

  def fallback(%{status: status}, _access) when status in [:error, :unreachable],
    do: :disconnected

  def fallback(%{status: :healthy}, _access), do: :connected

  @doc "Selects the staged path and resolves the declared requests for the given hosts."
  def attach(socket, hosts) do
    enabled? = Application.get_env(:zaq, :gateway_ui_licensing, false)

    socket =
      assign(socket,
        declarative_licensing?: enabled?,
        licensing_requests: %{},
        licensing_catalog_context: nil,
        licensing_history_recovery: nil,
        licensing_access: :unavailable,
        licensing_user: nil,
        licensing_hosts: hosts,
        licensing_ui_session: Ecto.UUID.generate()
      )

    if enabled?,
      do: socket |> put_private(:extension_catalog_listener, true) |> refresh(nil),
      else: socket
  end

  @doc "Reconciles installed contributions after catalog or authorization changes."
  def refresh(socket, server) do
    actor = Client.actor(socket.assigns.current_user, socket.assigns.licensing_ui_session)

    {access, context, requests, history_recovery} =
      requests(actor, socket.assigns.licensing_hosts)

    if context != socket.assigns.licensing_catalog_context do
      for {id, request} <- requests, socket.assigns.licensing_requests[id] == request do
        send_update(Host, id: id, catalog_changed: server)
      end
    end

    assign(socket,
      licensing_access: access,
      licensing_catalog_context: context,
      licensing_requests: requests,
      licensing_history_recovery: history_recovery,
      licensing_user: receipt_user(socket, access, server)
    )
  end

  defp receipt_user(socket, :available, _server), do: socket.assigns.current_user

  defp receipt_user(socket, :unavailable, server) when is_pid(server),
    do: socket.assigns.licensing_user

  defp receipt_user(_socket, _access, _server), do: nil

  defp requests(actor, hosts) do
    case Client.request(%{operation: :catalog}, actor, nil) do
      {:ok, context, catalog} ->
        requests =
          for {id, slot} <- hosts,
              {:ok, request} <- [Placements.contribution(catalog, @provider, slot)],
              into: %{} do
            {id, request}
          end

        {:available, context, requests, history_recovery(catalog, requests)}

      {:error, :unauthorized} ->
        {:restricted, nil, %{}, nil}

      _unavailable ->
        {:unavailable, nil, %{}, nil}
    end
  end

  defp history_recovery(catalog, %{"addons-extension-content" => %{target: target}}) do
    with {:contribution_id, id} <- target.destination,
         %{parameters: parameters} <-
           catalog.declarations[{@provider, :DECLARATION_ROLE_CONTRIBUTION, id}],
         true <- Enum.any?(parameters, &manual_selection?/1) do
      [
        %UiArgument{
          id: "manual_selection",
          value: %UiValue{value: {:boolean_value, true}}
        }
      ]
    else
      _unavailable -> nil
    end
  end

  defp history_recovery(_catalog, _requests), do: nil

  defp manual_selection?(parameter) do
    parameter.id == "manual_selection" and parameter.value_kind == :UI_VALUE_KIND_BOOLEAN and
      parameter.required != true
  end
end
