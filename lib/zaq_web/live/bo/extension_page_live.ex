defmodule ZaqWeb.Live.BO.ExtensionPageLive do
  @moduledoc """
  Hosts registered Gateway pages in the protected Back Office session.
  The URL identifies a page; the Engine catalog and scoped render authorize it.
  """

  use ZaqWeb, :live_view

  alias Zaq.Engine.Extension
  alias ZaqWeb.Components.BOLayout
  alias ZaqWeb.Components.DesignSystem.CardShell
  alias ZaqWeb.Components.ExtensionUI.{Client, Host, PageRoute}

  @host_id "extension-page-content"

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Zaq.PubSub, Extension.ui_bindings_topic())

    {:ok,
     socket
     |> put_private(:extension_catalog_listener, true)
     |> assign(
       host_id: @host_id,
       ui_session: Ecto.UUID.generate(),
       request: nil,
       route: nil,
       host_user: nil
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    uri = URI.parse(uri)
    socket = assign(socket, current_path: uri.path, route: {params, uri.query})
    {:noreply, resolve_page(socket)}
  end

  @impl true
  def handle_info({:extension_ui_catalog_changed, server}, socket) do
    next = resolve_page(socket)

    if next.assigns.request && next.assigns.request == socket.assigns.request do
      send_update(Host, id: @host_id, catalog_changed: server)
    end

    {:noreply, next}
  end

  def handle_info(:extension_page_denied, socket), do: {:noreply, unavailable(socket, nil)}

  def handle_info({:extension_ui_bindings_changed, server}, socket) do
    send_update(Host, id: @host_id, bindings_changed: server)
    {:noreply, socket}
  end

  def handle_info({:bo_authorization_changed, _scope}, socket),
    do: {:noreply, resolve_page(socket, :authorization)}

  @impl true
  def render(assigns) do
    ~H"""
    <BOLayout.bo_layout
      current_user={@current_user}
      flash={@flash}
      page_title={@page_title}
      current_path={@current_path}
    >
      <CardShell.card_shell id="extension-page-card" class="zaq-layout-stack">
        <p :if={is_nil(@request)} role="status">{gettext("This extension page is unavailable.")}</p>
        <.live_component
          module={Host}
          id={@host_id}
          request={@request}
          current_user={@host_user}
          receipt_scope={@route}
          navigation={:page_route}
        />
      </CardShell.card_shell>
    </BOLayout.bo_layout>
    """
  end

  defp resolve_page(socket, reason \\ :catalog) do
    {params, query} = socket.assigns.route
    user = socket.assigns.current_user
    actor = Client.actor(user, socket.assigns.ui_session)

    with {:ok, _context, catalog} <- Client.request(%{operation: :catalog}, actor, nil),
         {:ok, title, target} <- PageRoute.resolve(catalog, params, query) do
      assign(socket,
        page_title: title,
        request: %{surface: :page, target: target},
        host_user: user
      )
    else
      {:error, :unauthorized} -> unavailable(socket, nil)
      _unavailable when reason == :authorization -> unavailable(socket, nil)
      _unavailable -> unavailable(socket, user)
    end
  end

  defp unavailable(socket, user) do
    assign(socket, page_title: gettext("Extension"), request: nil, host_user: user)
  end
end
