defmodule ZaqWeb.Live.BO.AuthHook do
  @moduledoc """
  `on_mount` hook that authenticates LiveView connections for the BO section.

  Halts and redirects to the login page when no session is present, and to
  the password-change page when `must_change_password` is set on the user.
  """
  use ZaqWeb, :verified_routes

  import Phoenix.LiveView
  import Phoenix.Component

  alias Zaq.Accounts
  alias Zaq.Engine.Extension
  alias ZaqWeb.BOSession
  alias ZaqWeb.Components.ExtensionUI.Sidebar

  def on_mount(:default, _params, session, socket) do
    case session["user_id"] do
      nil ->
        {:halt, push_navigate(socket, to: ~p"/bo/login")}

      user_id ->
        user = Accounts.get_user(user_id)

        cond do
          is_nil(user) -> {:halt, push_navigate(socket, to: ~p"/bo/login")}
          BOSession.valid?(user, session["bo_session_nonce"]) -> authorize_user(socket, user)
          true -> {:halt, redirect(socket, to: ~p"/bo/login")}
        end
    end
  end

  defp authorize_user(socket, user) do
    if user.must_change_password and socket.view != ZaqWeb.Live.BO.System.ChangePasswordLive do
      {:halt, push_navigate(socket, to: ~p"/bo/change-password")}
    else
      {:cont, socket |> assign(:current_user, user) |> watch_extension_navigation()}
    end
  end

  defp watch_extension_navigation(socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Zaq.PubSub, Extension.ui_catalog_topic())
      Phoenix.PubSub.subscribe(Zaq.PubSub, Accounts.authorization_topic())
    end

    attach_hook(socket, :extension_navigation, :handle_info, &refresh_extension_navigation/2)
  end

  defp refresh_extension_navigation({:extension_ui_catalog_changed, _server}, socket),
    do: refresh_sidebar(socket)

  defp refresh_extension_navigation({:bo_authorization_changed, scope}, socket) do
    if scope in [:roles, socket.assigns.current_user.id],
      do: refresh_sidebar(socket),
      else: {:halt, socket}
  end

  defp refresh_extension_navigation(_message, socket), do: {:cont, socket}

  defp refresh_sidebar(socket) do
    Sidebar.refresh()

    if socket.private[:extension_catalog_listener], do: {:cont, socket}, else: {:halt, socket}
  end
end
