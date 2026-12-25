defmodule ZaqWeb.Live.BO.ExtensionLicensing do
  @moduledoc """
  Mounts Gateway licensing contributions for the paired Add-ons and Dashboard
  rollout. A mounted page uses one licensing path for its lifetime.
  """

  import Phoenix.Component
  import Phoenix.LiveView, only: [put_private: 3, send_update: 2]

  alias ZaqWeb.Components.ExtensionUI.{Client, Host, Placements}

  @provider "gateway.licensing"

  @doc "Selects the staged path and resolves the declared requests for the given hosts."
  def attach(socket, hosts) do
    enabled? = Application.get_env(:zaq, :gateway_ui_licensing, false)

    socket =
      assign(socket,
        declarative_licensing?: enabled?,
        licensing_requests: %{},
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
    {access, requests} = requests(actor, socket.assigns.licensing_hosts)

    for {id, request} <- requests, socket.assigns.licensing_requests[id] == request do
      send_update(Host, id: id, catalog_changed: server)
    end

    assign(socket,
      licensing_access: access,
      licensing_requests: requests,
      licensing_user: receipt_user(socket, access, server)
    )
  end

  defp receipt_user(socket, :available, _server), do: socket.assigns.current_user

  defp receipt_user(socket, :unavailable, server) when is_pid(server),
    do: socket.assigns.licensing_user

  defp receipt_user(_socket, _access, _server), do: nil

  defp requests(actor, hosts) do
    case Client.request(%{operation: :catalog}, actor, nil) do
      {:ok, _context, catalog} ->
        requests =
          for {id, slot} <- hosts,
              {:ok, request} <- [Placements.contribution(catalog, @provider, slot)],
              into: %{} do
            {id, request}
          end

        {:available, requests}

      {:error, :unauthorized} ->
        {:restricted, %{}}

      _unavailable ->
        {:unavailable, %{}}
    end
  end
end
