defmodule ZaqWeb.Components.ExtensionUI.Sidebar do
  @moduledoc """
  Loads the current operator's extension links for the shared sidebar.
  Catalog and account changes clear old links before loading new ones.
  """

  use ZaqWeb, :live_component

  alias ZaqWeb.Components.BOLayout
  alias ZaqWeb.Components.ExtensionUI.{Client, Placements}

  @id "extension-sidebar"

  @doc "Refreshes extension navigation in the owning Back Office LiveView."
  def refresh, do: send_update(__MODULE__, id: @id, refresh: true)

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       id: @id,
       ui_session: Ecto.UUID.generate(),
       actor: nil,
       entries: [],
       lookup: nil
     )}
  end

  @impl true
  def update(%{refresh: true}, socket), do: {:ok, load(socket, socket.assigns.actor)}

  def update(%{current_user: user, current_path: path, sections: sections}, socket) do
    actor = Client.actor(user, socket.assigns.ui_session)
    socket = assign(socket, current_path: path, sections: sections)

    if actor == socket.assigns.actor,
      do: {:ok, socket},
      else: {:ok, load(assign(socket, :actor, actor), actor)}
  end

  @impl true
  def handle_async({:menu, ref}, {:ok, entries}, %{assigns: %{lookup: ref}} = socket),
    do: {:noreply, assign(socket, entries: entries, lookup: nil)}

  def handle_async({:menu, _ref}, _result, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="bo-sidebar-sections">
      <BOLayout.sidebar_navigation
        sections={@sections}
        entries={@entries}
        current_path={@current_path}
      />
    </div>
    """
  end

  defp load(socket, actor) do
    socket = assign(socket, entries: [], lookup: nil)

    if connected?(socket) && actor do
      ref = make_ref()

      socket
      |> assign(:lookup, ref)
      |> start_async({:menu, ref}, fn -> menu(actor) end)
    else
      socket
    end
  end

  defp menu(actor) do
    case Client.request(%{operation: :catalog}, actor, nil) do
      {:ok, _context, catalog} -> Placements.menu(catalog)
      _unavailable -> []
    end
  end
end
