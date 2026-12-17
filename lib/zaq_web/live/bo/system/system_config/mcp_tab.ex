defmodule ZaqWeb.Live.BO.System.SystemConfig.MCPTab do
  @moduledoc """
  Tab component for the BO system configuration page.
  """
  use ZaqWeb, :html
  alias Phoenix.LiveView.JS
  alias ZaqWeb.Components.BOModal

  # ── MCP Administration Panel ────────────────────────────────────────────

  attr :entries, :list, required: true
  attr :total_count, :integer, required: true
  attr :page, :integer, required: true
  attr :per_page, :integer, required: true
  attr :filter_name, :string, required: true
  attr :filter_type, :string, required: true
  attr :filter_status, :string, required: true
  attr :form, :any, required: true
  attr :rows, :map, required: true
  attr :modal, :boolean, required: true
  attr :action, :atom, required: true
  attr :delete_confirm_modal, :boolean, required: true

  def panel(assigns) do
    ~H"""
    <div
      class="rounded-2xl border shadow-sm overflow-hidden"
      style="background-color: var(--zaq-surface-color-raised); border-color: var(--zaq-border-color-default);"
    >
      <div
        class="px-8 py-5 border-b flex items-center justify-between"
        style="border-color: var(--zaq-border-color-default); background-color: var(--zaq-surface-color-base);"
      >
        <div>
          <h2
            class="font-mono text-[0.95rem] font-bold"
            style="color: var(--zaq-text-color-body-default);"
          >
            MCP Administration
          </h2>
          <p
            class="font-mono text-[0.75rem] mt-0.5"
            style="color: var(--zaq-text-color-body-tertiary);"
          >
            Manage Model Context Protocol endpoints and test tool loading.
          </p>
        </div>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click="new_mcp_endpoint"
          variant={:primary}
          class="zaq-focus-visible"
        >
          + Add MCP
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>

      <form
        id="mcp-endpoint-filter-form"
        phx-change="filter_mcp_endpoints"
        class="px-8 py-4 border-b grid grid-cols-3 gap-3"
        style="border-color: var(--zaq-border-color-default);"
      >
        <input
          type="text"
          name="mcp_filter_name"
          value={@filter_name}
          phx-debounce="300"
          placeholder="Search by name"
          class="zaq-control-text"
        />
        <div class="relative">
          <select
            name="mcp_filter_type"
            class="w-full zaq-control-select"
          >
            <option value="all" selected={@filter_type == "all"}>All types</option>
            <option value="local" selected={@filter_type == "local"}>Local</option>
            <option value="remote" selected={@filter_type == "remote"}>Remote</option>
          </select>
          <svg
            class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
            style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </div>
        <div class="relative">
          <select
            name="mcp_filter_status"
            class="w-full zaq-control-select"
          >
            <option value="all" selected={@filter_status == "all"}>All statuses</option>
            <option value="enabled" selected={@filter_status == "enabled"}>Enabled</option>
            <option value="disabled" selected={@filter_status == "disabled"}>Disabled</option>
          </select>
          <svg
            class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
            fill="none"
            stroke="currentColor"
            viewBox="0 0 24 24"
            aria-hidden="true"
            style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
          >
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
          </svg>
        </div>
      </form>

      <div :if={@entries == []} class="px-8 py-10 text-center">
        <p class="font-mono text-[0.85rem]" style="color: var(--zaq-text-color-body-secondary);">
          No MCP entries found.
        </p>
      </div>

      <div :if={@entries != []} class="divide-y divide-[var(--zaq-border-color-default)]">
        <div :for={entry <- @entries} class="px-8 py-4 flex items-center justify-between gap-4">
          <div class="min-w-0 flex items-start gap-3">
            <div class="mt-0.5 inline-flex h-7 w-7 shrink-0 items-center justify-center overflow-hidden rounded-lg">
              <ZaqWeb.Components.MCPEndpointIcons.icon
                endpoint_key={entry.predefined_id}
                class="h-7 w-7"
              />
            </div>
            <div class="min-w-0">
              <div class="flex items-center gap-2">
                <p
                  class="font-mono text-[0.82rem] font-semibold truncate"
                  style="color: var(--zaq-text-color-body-default);"
                >
                  {entry.name}
                </p>
                <span class={[
                  "h-2 w-2 rounded-full",
                  if(entry.status == "enabled",
                    do: "zaq-status-dot--active",
                    else: "zaq-status-dot--inactive"
                  )
                ]} />
              </div>
              <p
                class="font-mono text-[0.7rem] mt-0.5"
                style="color: var(--zaq-text-color-body-tertiary);"
              >
                {entry.type}<span :if={entry.predefined?}> · predefined</span>
              </p>
              <p
                :if={entry.description}
                class="font-mono text-[0.7rem] mt-0.5 truncate"
                style="color: var(--zaq-text-color-body-tertiary);"
              >
                {entry.description}
              </p>
            </div>
          </div>
          <div class="flex items-center gap-2">
            <ZaqWeb.Components.DesignSystem.Button.button
              :if={not entry.persisted? and entry.predefined?}
              type="button"
              phx-click="enable_predefined_mcp"
              phx-value-predefined_id={entry.predefined_id}
              variant={:secondary}
              class="zaq-focus-visible"
            >
              Enable
              <span :if={entry.auto_enabled} class="ml-1" title="Immediately available">⚡</span>
            </ZaqWeb.Components.DesignSystem.Button.button>
            <ZaqWeb.Components.DesignSystem.Button.button
              :if={entry.persisted?}
              type="button"
              phx-click="edit_mcp_endpoint"
              phx-value-id={entry.id}
              variant={:secondary}
              class="zaq-focus-visible"
            >
              Edit
            </ZaqWeb.Components.DesignSystem.Button.button>
            <ZaqWeb.Components.DesignSystem.Button.button
              :if={entry.persisted?}
              id={"mcp-test-button-#{entry.id}"}
              phx-click="test_mcp_endpoint"
              phx-value-id={entry.id}
              type="submit"
              variant={:secondary}
              class="zaq-focus-visible mcp-test-button"
              loading
              loading_label="Testing..."
            >Test</ZaqWeb.Components.DesignSystem.Button.button>
          </div>
        </div>
      </div>

      <div
        :if={@total_count > 0}
        class="px-8 py-3 border-t flex items-center justify-between"
        style="border-color: var(--zaq-border-color-default);"
      >
        <span class="font-mono text-[0.68rem]" style="color: var(--zaq-text-color-body-tertiary);">
          {@page * @per_page - @per_page + 1}–{min(@page * @per_page, @total_count)} of {@total_count}
        </span>
        <div class="flex gap-1">
          <ZaqWeb.Components.DesignSystem.Button.button
            :if={@page > 1}
            type="button"
            phx-click="change_mcp_page"
            phx-value-page={@page - 1}
            variant={:secondary}
            class="zaq-focus-visible"
          >
            ← Prev
          </ZaqWeb.Components.DesignSystem.Button.button>
          <ZaqWeb.Components.DesignSystem.Button.button
            :if={@page * @per_page < @total_count}
            type="button"
            phx-click="change_mcp_page"
            phx-value-page={@page + 1}
            variant={:secondary}
            class="zaq-focus-visible"
          >
            Next →
          </ZaqWeb.Components.DesignSystem.Button.button>
        </div>
      </div>
    </div>

    <BOModal.form_dialog
      :if={@modal}
      id="mcp-endpoint-modal"
      cancel_event="close_mcp_endpoint_modal"
      title={if @action == :edit, do: "Edit MCP Endpoint", else: "New MCP Endpoint"}
      max_width_class="zaq-modal--width-3xl"
    >
      <.form
        id="mcp-endpoint-form"
        for={@form}
        phx-change="validate_mcp_endpoint"
        phx-submit="save_mcp_endpoint"
        class="space-y-4"
      >
        <p
          :for={{msg, opts} <- Keyword.get_values(@form.errors, :base)}
          class="whitespace-pre-line font-mono text-[0.72rem] border rounded-xl px-3 py-2"
          style="color: var(--zaq-text-color-body-danger); background-color: var(--zaq-surface-color-danger); border-color: var(--zaq-border-color-danger);"
        >
          {translate_error({msg, opts})}
        </p>

        <div class="grid grid-cols-1 gap-4 md:grid-cols-[minmax(0,1fr)_160px_160px]">
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Name
            </label>
            <input
              type="text"
              name="mcp_endpoint[name]"
              value={@form[:name].value}
              class="w-full zaq-control-text"
            />
          </div>
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Status
            </label>
            <ZaqWeb.Components.DesignSystem.Switch.switch
              name="mcp_endpoint[status]"
              value={@form[:status].value}
              checked={@form[:status].value == "enabled"}
              mode={:enum}
              on_value="enabled"
              off_value="disabled"
              on_label="Enabled"
              off_label="Disabled"
              label="Status"
              phx-click={
                if @form[:status].value == "enabled" do
                  JS.set_attribute({"value", "disabled"},
                    to: "#mcp-endpoint-form input[name='mcp_endpoint[status]']"
                  )
                else
                  JS.set_attribute({"value", "enabled"},
                    to: "#mcp-endpoint-form input[name='mcp_endpoint[status]']"
                  )
                end
                |> JS.dispatch("change", to: "#mcp-endpoint-form")
              }
            />
          </div>
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Timeout (ms)
            </label>
            <input
              type="number"
              min="1"
              name="mcp_endpoint[timeout_ms]"
              value={@form[:timeout_ms].value || 5000}
              class="w-full zaq-control-text"
            />
          </div>
        </div>

        <input
          type="hidden"
          name="mcp_endpoint[predefined_id]"
          value={@form[:predefined_id].value || ""}
        />

        <div class="grid grid-cols-1 gap-4 md:grid-cols-[160px_minmax(0,1fr)]">
          <div>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Type
            </label>
            <div class="relative">
              <select
                name="mcp_endpoint[type]"
                class="w-full zaq-control-select"
              >
                <option value="local" selected={@form[:type].value == "local"}>local</option>
                <option value="remote" selected={@form[:type].value == "remote"}>remote</option>
              </select>
              <svg
                class="pointer-events-none absolute right-2 top-1/2 h-4 w-4 -translate-y-1/2"
                fill="none"
                stroke="currentColor"
                viewBox="0 0 24 24"
                aria-hidden="true"
                style="color: var(--zaq-text-color-body-tertiary); background-color: var(--zaq-surface-color-raised);"
              >
                <path
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  stroke-width="2"
                  d="M19 9l-7 7-7-7"
                />
              </svg>
            </div>
          </div>

          <div :if={@form[:type].value == "local"}>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              Command
            </label>
            <input
              type="text"
              name="mcp_endpoint[command]"
              value={@form[:command].value || ""}
              class="w-full zaq-control-text"
            />
          </div>

          <div :if={@form[:type].value == "remote"}>
            <label
              class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
              style="color: var(--zaq-text-color-body-secondary);"
            >
              URL
            </label>
            <input
              type="text"
              name="mcp_endpoint[url]"
              value={@form[:url].value || ""}
              class="w-full zaq-control-text"
            />
          </div>
        </div>

        <div :if={@form[:type].value == "local"} class="space-y-4">
          <.mcp_args_rows rows={@rows.args} collection="args" label="Args" placeholder="--flag" />

          <.mcp_kv_rows
            rows={@rows.environments}
            collection="environments"
            label="Environments"
            key_placeholder="KEY"
            value_placeholder="value"
          />

          <.mcp_secret_kv_rows
            rows={@rows.secret_environments}
            collection="secret_environments"
            label="Secret environments"
            key_placeholder="SECRET_KEY"
          />
        </div>

        <div :if={@form[:type].value == "remote"} class="space-y-4">
          <.mcp_kv_rows
            rows={@rows.headers}
            collection="headers"
            label="Headers"
            key_placeholder="Header-Name"
            value_placeholder="value"
          />

          <.mcp_secret_kv_rows
            rows={@rows.secret_headers}
            collection="secret_headers"
            label="Secret headers"
            key_placeholder="Authorization"
          />
        </div>

        <div>
          <label
            class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider block mb-2"
            style="color: var(--zaq-text-color-body-secondary);"
          >
            Settings (JSON)
          </label>
          <textarea
            name="mcp_endpoint[settings_text]"
            rows="4"
            class="w-full zaq-control-text"
          >{@rows.settings}</textarea>
        </div>
      </.form>

      <:actions>
        <ZaqWeb.Components.DesignSystem.Button.button
          :if={@action == :edit}
          type="button"
          phx-click="open_delete_mcp_endpoint_confirm"
          variant={:tertiary}
          danger
          class="zaq-focus-visible"
        >
          <.icon name="hero-trash" class="h-4 w-4" /> Delete endpoint
        </ZaqWeb.Components.DesignSystem.Button.button>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="submit"
          form="mcp-endpoint-form"
          variant={:primary}
          class="zaq-focus-visible"
        >
          Save endpoint
        </ZaqWeb.Components.DesignSystem.Button.button>
      </:actions>

      <ZaqWeb.Components.BOModal.confirm_dialog
        :if={@delete_confirm_modal}
        id="mcp-endpoint-delete-confirm"
        cancel_event="cancel_delete_mcp_endpoint"
        confirm_event="confirm_delete_mcp_endpoint"
        title="Delete MCP Endpoint?"
        message="This action removes the endpoint. Associated runtime tools will be unsynced from active agents."
        confirm_label="Delete"
        cancel_label="Cancel"
      />
    </BOModal.form_dialog>
    """
  end

  attr :rows, :list, required: true
  attr :collection, :string, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: ""

  defp mcp_args_rows(assigns) do
    ~H"""
    <div>
      <div class="mb-2 flex items-center justify-between">
        <label
          class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider"
          style="color: var(--zaq-text-color-body-secondary);"
        >
          {@label}
        </label>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click="add_mcp_row"
          phx-value-collection={@collection}
          variant={:secondary}
          class="zaq-focus-visible"
        >
          + Add
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>
      <div class="space-y-2">
        <div
          :for={{row, idx} <- Enum.with_index(@rows)}
          class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-2"
        >
          <input
            type="text"
            name={"mcp_endpoint[#{@collection}_rows][#{idx}][value]"}
            value={row["value"]}
            placeholder={@placeholder}
            class="w-full zaq-control-text"
          />
          <.mcp_row_delete_button collection={@collection} index={idx} />
        </div>
      </div>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :collection, :string, required: true
  attr :label, :string, required: true
  attr :key_placeholder, :string, default: "KEY"
  attr :value_placeholder, :string, default: "value"

  defp mcp_kv_rows(assigns) do
    ~H"""
    <div>
      <div class="mb-2 flex items-center justify-between">
        <label
          class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider"
          style="color: var(--zaq-text-color-body-secondary);"
        >
          {@label}
        </label>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click="add_mcp_row"
          phx-value-collection={@collection}
          variant={:secondary}
          class="zaq-focus-visible"
        >
          + Add
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>
      <div class="space-y-2">
        <div
          :for={{row, idx} <- Enum.with_index(@rows)}
          class="grid grid-cols-[minmax(0,1fr)_minmax(0,1fr)_auto] items-center gap-2"
        >
          <input
            type="text"
            name={"mcp_endpoint[#{@collection}_rows][#{idx}][key]"}
            value={row["key"]}
            placeholder={@key_placeholder}
            class="w-full zaq-control-text"
          />
          <input
            type="text"
            name={"mcp_endpoint[#{@collection}_rows][#{idx}][value]"}
            value={row["value"]}
            placeholder={@value_placeholder}
            class="w-full zaq-control-text"
          />
          <.mcp_row_delete_button collection={@collection} index={idx} />
        </div>
      </div>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :collection, :string, required: true
  attr :label, :string, required: true
  attr :key_placeholder, :string, default: "KEY"

  defp mcp_secret_kv_rows(assigns) do
    ~H"""
    <div>
      <div class="mb-2 flex items-center justify-between">
        <label
          class="font-mono text-[0.7rem] font-semibold uppercase tracking-wider"
          style="color: var(--zaq-text-color-body-secondary);"
        >
          {@label}
        </label>
        <ZaqWeb.Components.DesignSystem.Button.button
          type="button"
          phx-click="add_mcp_row"
          phx-value-collection={@collection}
          variant={:secondary}
          class="zaq-focus-visible"
        >
          + Add
        </ZaqWeb.Components.DesignSystem.Button.button>
      </div>
      <div class="space-y-2">
        <div
          :for={{row, idx} <- Enum.with_index(@rows)}
          class="grid grid-cols-[minmax(0,1fr)_minmax(0,1fr)_auto] items-center gap-2"
        >
          <input
            type="text"
            name={"mcp_endpoint[#{@collection}_rows][#{idx}][key]"}
            value={row["key"]}
            placeholder={@key_placeholder}
            class="w-full zaq-control-text"
          />
          <.secret_input
            id={"mcp-#{@collection}-#{idx}"}
            name={"mcp_endpoint[#{@collection}_rows][#{idx}][value]"}
            value={row["value"]}
            input_class="w-full zaq-control-text zaq-control-secret"
            button_class="zaq-control-secret-toggle"
            wrapper_class="relative"
          />
          <.mcp_row_delete_button collection={@collection} index={idx} />
        </div>
      </div>
    </div>
    """
  end

  attr :collection, :string, required: true
  attr :index, :integer, required: true

  defp mcp_row_delete_button(assigns) do
    ~H"""
    <ZaqWeb.Components.DesignSystem.Button.button
      type="button"
      phx-click="remove_mcp_row"
      phx-value-collection={@collection}
      phx-value-index={@index}
      aria-label="Remove row"
      title="Remove row"
      variant={:tertiary}
      danger
      icon_only
      icon="hero-trash"
      class="zaq-focus-visible"
    >
      <.icon name="hero-trash" class="h-4 w-4" />
    </ZaqWeb.Components.DesignSystem.Button.button>
    """
  end
end
