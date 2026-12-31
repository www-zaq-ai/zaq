defmodule ZaqWeb.Components.AgentToolsPicker do
  @moduledoc """
  Shared BO tool discovery and selection for Agents and Skills.

  Used by both the configured-agent form (`ZaqWeb.Live.BO.AI.AgentsLive`) and the
  skill form (`ZaqWeb.Live.BO.AI.SkillsLive`) so the selection UX stays identical
  across pages.

  - `selected_tools_panel/1` renders native and external grants, including
    unavailable selections. Emits `"remove_tool"` (`%{"key" => tool_key}`).
  - `selected_mcp_panel/1` renders the selected MCP endpoints with an enabled/disabled
    status dot and a fallback for unknown ids. Emits `"remove_mcp"` (`%{"id" => id}`).

  Colors use `--zaq-*` semantic tokens (via inline `style` for one-off swaps and the
  `.zaq-cap-*` classes in `styles.css` for hover/divider affordances) so both panels
  adapt to dark mode. The host LiveView must handle the emitted events.
  """

  use ZaqWeb, :html

  alias Zaq.ActionCatalog
  alias Zaq.Agent.Tools.Registry
  alias ZaqWeb.Live.BO.AI.BOActor

  @doc "Returns native tools and the external catalog visible to the current editor."
  def tool_catalog(nil), do: Registry.tools()

  def tool_catalog(user) do
    external =
      case ActionCatalog.browse(BOActor.session_actor(user)) do
        {:ok, actions} -> Enum.map(actions, &external_tool/1)
        {:error, _} -> []
      end

    Registry.tools() ++ Enum.sort_by(external, & &1.option_label)
  end

  defp external_tool(action) do
    %{
      key: action.reference,
      label: action.name,
      description: action.description,
      source_label: "External Action · v#{action.version}",
      option_label: "#{action.name} (#{action.key} · v#{action.version} · External Action)"
    }
  end

  @doc "Prepares the same searchable options for both tool pickers."
  def tool_options(tools, selected) do
    tools
    |> Enum.reject(&(&1.key in selected))
    |> Enum.map(&{Map.get(&1, :option_label) || "#{&1.label} (#{&1.key})", &1.key})
  end

  @doc "Checks that the picker offered this exact selection."
  def selectable_tool?(tools, key), do: Enum.any?(tools, &(&1.key == key))

  @doc """
  Renders the panel of selected tools.

  Expects the full registry `tools` list (maps with `:key`, `:label`,
  `:description`) and the `selected_keys` currently chosen. Keys that are no
  longer present in `tools` are rendered as unavailable external Actions or
  removed native tools.
  """
  attr :tools, :list, required: true
  attr :selected_keys, :list, required: true

  def selected_tools_panel(assigns) do
    tool_index = Map.new(assigns.tools, &{&1.key, &1})

    selected_tools =
      Enum.map(assigns.selected_keys, &(Map.get(tool_index, &1) || missing_tool(&1)))

    assigns = assign(assigns, :selected_tools, selected_tools)

    ~H"""
    <div class="zaq-cap-panel rounded-lg border">
      <div
        :if={@selected_tools == []}
        class="px-3 py-2 font-mono text-[0.68rem]"
        style="color: var(--zaq-text-color-body-tertiary)"
      >
        No tools selected.
      </div>
      <div :if={@selected_tools != []} class="zaq-cap-divide max-h-44 overflow-y-auto">
        <div
          :for={tool <- @selected_tools}
          data-selected-tool-key={tool.key}
          class="zaq-cap-row flex items-start justify-between gap-3 px-3 py-2"
          style={Map.get(tool, :ghost) && "background-color: var(--zaq-surface-color-danger)"}
        >
          <div>
            <p
              class="font-mono text-[0.72rem]"
              style={
                if(Map.get(tool, :ghost),
                  do: "color: var(--zaq-text-color-body-danger)",
                  else: "color: var(--zaq-text-color-body-default)"
                )
              }
            >
              {tool.label}
              <span :if={Map.get(tool, :source_label)} class="zaq-text-caption">
                · {tool.source_label}
              </span>
              <span
                :if={Map.get(tool, :ghost)}
                class="ml-1.5 inline-block rounded px-1 py-px font-mono text-[0.58rem]"
                style="background-color: var(--zaq-surface-color-danger); color: var(--zaq-text-color-body-danger)"
              >
                Removed
              </span>
            </p>
            <p
              class="font-mono text-[0.64rem]"
              style="color: var(--zaq-text-color-body-tertiary)"
            >
              {tool.description}
            </p>
          </div>
          <button
            type="button"
            phx-click="remove_tool"
            phx-value-key={tool.key}
            class="zaq-cap-remove w-6 h-6 rounded border"
            aria-label={"Remove #{tool.label}"}
          >
            <svg
              class="w-3.5 h-3.5 mx-auto"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              viewBox="0 0 24 24"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
            </svg>
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp missing_tool(key) do
    if ActionCatalog.reference?(key) do
      %{
        key: key,
        label: "Unavailable external Action",
        description: "This grant is retained until you remove it."
      }
    else
      %{
        key: key,
        label: key,
        description: "This tool has been removed from the system.",
        ghost: true
      }
    end
  end

  @doc """
  Renders the panel of selected MCP endpoints.

  Expects the full `mcp_endpoints` list (structs/maps with `:id`, `:name`, `:status`)
  and the `selected_endpoint_ids` currently chosen. Ids not present in `mcp_endpoints`
  render as an "Unknown MCP" fallback.
  """
  attr :mcp_endpoints, :list, required: true
  attr :selected_endpoint_ids, :list, required: true

  def selected_mcp_panel(assigns) do
    endpoint_index = Map.new(assigns.mcp_endpoints, &{&1.id, &1})

    selected_mcp_endpoints =
      Enum.map(assigns.selected_endpoint_ids, fn endpoint_id ->
        Map.get(endpoint_index, endpoint_id) ||
          %{id: endpoint_id, name: "Unknown MCP ##{endpoint_id}", status: "disabled"}
      end)

    assigns = assign(assigns, :selected_mcp_endpoints, selected_mcp_endpoints)

    ~H"""
    <div class="zaq-cap-panel rounded-lg border">
      <div
        :if={@selected_mcp_endpoints == []}
        class="px-3 py-2 font-mono text-[0.68rem]"
        style="color: var(--zaq-text-color-body-tertiary)"
      >
        No MCP endpoints selected.
      </div>
      <div
        :if={@selected_mcp_endpoints != []}
        class="zaq-cap-divide max-h-44 overflow-y-auto"
      >
        <div
          :for={endpoint <- @selected_mcp_endpoints}
          data-selected-mcp-endpoint-id={endpoint.id}
          class="zaq-cap-row flex items-start justify-between gap-3 px-3 py-2"
        >
          <div>
            <p
              class="flex items-center gap-2 font-mono text-[0.72rem]"
              style="color: var(--zaq-text-color-body-default)"
            >
              <span
                class="h-2 w-2 rounded-full"
                style={
                  if(endpoint.status == "enabled",
                    do: "background-color: var(--zaq-text-color-body-success)",
                    else: "background-color: var(--zaq-text-color-body-danger)"
                  )
                }
              />
              {endpoint.name}
            </p>
          </div>
          <button
            type="button"
            phx-click="remove_mcp"
            phx-value-id={endpoint.id}
            class="zaq-cap-remove w-6 h-6 rounded border"
          >
            <svg
              class="w-3.5 h-3.5 mx-auto"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              viewBox="0 0 24 24"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
            </svg>
          </button>
        </div>
      </div>
    </div>
    """
  end
end
