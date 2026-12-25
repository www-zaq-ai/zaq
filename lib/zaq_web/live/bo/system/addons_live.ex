defmodule ZaqWeb.Live.BO.System.AddonsLive do
  @moduledoc "Introduces Add-ons and hosts Gateway license management for super admins."
  use ZaqWeb, :live_view

  import ZaqWeb.Components.DesignSystem.FeedbackBanner, only: [feedback_banner: 1]

  alias ZaqWeb.Components.DesignSystem.{Button, CardShell, FilePicker}
  alias ZaqWeb.Components.ExtensionUI.Host
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.ExtensionLicensing
  alias ZaqWeb.Live.BO.System.LicenseComponent

  @addon_examples [
    %{
      id: "ontology",
      name: "Ontology Management",
      description:
        "Build and manage your organization's knowledge graph with automated entity extraction and relationship mapping.",
      icon: "hero-share"
    },
    %{
      id: "knowledge-gap",
      name: "Knowledge Gap Detection",
      description:
        "Automatically identify missing information and suggest content that should be added to your knowledge base.",
      icon: "hero-magnifying-glass"
    },
    %{
      id: "knowledge-update",
      name: "Knowledge Update",
      description:
        "Automatically refresh and update your knowledge base as source documents change, keeping answers accurate over time.",
      icon: "hero-arrow-path"
    },
    %{
      id: "document-update",
      name: "Document Update",
      description:
        "Track document revisions and propagate changes through the knowledge pipeline automatically on every update.",
      icon: "hero-pencil-square"
    }
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       current_path: ~p"/bo/addons",
       addon_examples: @addon_examples,
       busy_licensing_hosts: MapSet.new(),
       manage_licenses?: BOActor.super_admin?(socket.assigns.current_user)
     )
     |> ExtensionLicensing.attach([
       {"addons-extension-intro", "addons.intro.actions"},
       {"addons-extension-content", "addons.content"}
     ])}
  end

  @impl true
  def handle_info({:extension_ui_catalog_changed, server}, socket),
    do: {:noreply, ExtensionLicensing.refresh(socket, server)}

  def handle_info({:bo_authorization_changed, _scope}, socket),
    do: {:noreply, ExtensionLicensing.refresh(socket, nil)}

  def handle_info(:extension_ui_refresh_after_mutation, socket) do
    host = "addons-extension-content"

    if socket.assigns.licensing_requests[host] do
      send_update(Host, id: host, catalog_changed: nil)
      {:noreply, update(socket, :busy_licensing_hosts, &MapSet.put(&1, host))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:extension_ui_busy, host, busy?}, socket) do
    {:noreply,
     update(socket, :busy_licensing_hosts, fn hosts ->
       if busy?, do: MapSet.put(hosts, host), else: MapSet.delete(hosts, host)
     end)}
  end

  @impl true
  def handle_event("reload-licensing", _params, socket),
    do: {:noreply, ExtensionLicensing.refresh(socket, nil)}

  defp disconnected_picker(assigns) do
    ~H"""
    <FilePicker.inline_file_form
      id="addons-offline-picker"
      form_id="addons-offline-upload"
      heading={gettext("Already have a license?")}
    >
      <FilePicker.file_picker
        id="addons-offline-file"
        upload={nil}
        label={gettext("Select .zaqlic file")}
        prompt={gettext("Select .zaqlic file…")}
        accept=".zaqlic"
        describedby="addons-offline-file-hint"
      />
      <Button.button variant={:secondary} type="submit" disabled>
        {gettext("Upload license")}
      </Button.button>
      <:feedback>
        <FilePicker.file_feedback
          hint_id="addons-offline-file-hint"
          hint={
            gettext("One .zaqlic file up to 32 KiB. Online-only and offline licenses are accepted.")
          }
        />
      </:feedback>
    </FilePicker.inline_file_form>
    """
  end

  defp receipt_status_labels do
    %{
      ITEM_STATUS_APPLIED: gettext("Activated by Gateway"),
      ITEM_STATUS_STAGED: gettext("Loaded, not active"),
      ITEM_STATUS_UNCHANGED: gettext("Already loaded"),
      ITEM_STATUS_INVALID: gettext("Rejected")
    }
  end

  attr :show_actions, :boolean, default: true
  slot :inner_block

  defp addons_intro(assigns) do
    ~H"""
    <div
      id="addons-intro"
      class="rounded-xl border p-6 text-center sm:p-8"
      style="background-color: var(--zaq-surface-color-raised); border-color: var(--zaq-border-color-default);"
    >
      <div
        class="mx-auto mb-4 grid size-14 place-items-center rounded-2xl"
        style="background-color: var(--zaq-surface-color-accent); color: var(--zaq-icon-color-accent);"
        aria-hidden="true"
      >
        <.icon name="hero-lock-closed" class="zaq-icon-md" />
      </div>
      <h2 class="zaq-text-h2 mb-2 font-mono font-bold">Unlock the full power of ZAQ</h2>
      <p
        class="zaq-text-body-sm mx-auto max-w-md font-mono"
        style="color: var(--zaq-text-color-body-secondary);"
      >
        Request add-ons to enable premium features including advanced AI capabilities,
        integrations, and more.
      </p>
      <Button.button
        id="request-addons"
        class="mt-6"
        href="mailto:sales@zaq.ai?subject=Add-on%20Request&body=Company%20Name:%0AContact%20Name:%0ANumber%20of%20Users:%0A"
      >
        Request Add-ons
      </Button.button>
      <div
        :if={@inner_block != []}
        hidden={not @show_actions}
        class="mt-6 border-t pt-6"
        style="border-color: var(--zaq-border-color-default);"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end
