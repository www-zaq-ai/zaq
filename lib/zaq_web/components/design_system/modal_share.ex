defmodule ZaqWeb.Components.DesignSystem.ModalShare do
  @moduledoc """
  BO ingestion sharing modal for single items and bulk permission changes.
  """

  use Phoenix.Component

  import ZaqWeb.Components.SearchableSelect
  import ZaqWeb.Components.DesignSystem.IngestionFileIcon, only: [file_icon: 1]
  import ZaqWeb.CoreComponents, only: [icon: 1]

  alias Phoenix.LiveView.JS
  alias ZaqWeb.Components.DesignSystem.IngestionFileIcon

  attr :modal_name, :string, required: true
  attr :modal_error, :string, default: nil
  attr :share_modal_is_folder, :boolean, default: false
  attr :share_modal_is_public, :boolean, default: false
  attr :share_modal_original_is_public, :boolean, default: false
  attr :share_modal_public_inherited?, :boolean, default: false
  attr :share_modal_removed?, :boolean, default: false
  attr :share_modal_permissions, :list, required: true
  attr :share_modal_targets_options, :list, required: true
  attr :share_modal_pending, :list, required: true
  attr :share_modal_read_only, :boolean, default: false
  attr :share_modal_notice, :string, default: nil
  attr :share_modal_bulk, :boolean, default: false
  attr :share_modal_files, :list, default: []
  attr :share_modal_bulk_access, :map, default: nil
  attr :share_modal_public_change, :atom, default: :keep
  attr :share_modal_search, :string, default: ""
  attr :share_modal_expanded_target, :string, default: nil

  def modal_share(assigns) do
    query = assigns.share_modal_search |> String.trim() |> String.downcase()

    rows = bulk_recipient_rows(assigns.share_modal_bulk_access, assigns.share_modal_pending)
    row_keys = MapSet.new(rows, & &1.key)

    targets =
      Enum.filter(assigns.share_modal_targets_options, &share_matches?(elem(&1, 0), query))

    assigns =
      assigns
      |> assign(
        :visible_permissions,
        Enum.filter(assigns.share_modal_permissions, &share_matches?(permission_name(&1), query))
      )
      |> assign(
        :visible_sharing,
        Enum.filter(
          rows,
          &(share_matches?(&1.name, query) or pending_entry_changes?(&1.entry) or
              &1.key == assigns.share_modal_expanded_target)
        )
      )
      |> assign(
        :visible_targets,
        targets
      )
      |> assign(
        :directory_targets,
        Enum.reject(targets, &MapSet.member?(row_keys, to_string(elem(&1, 1))))
      )
      |> assign(
        :pending_count,
        pending_change_count(assigns.share_modal_pending) +
          if(assigns.share_modal_public_change != :keep, do: 1, else: 0)
      )

    ~H"""
    <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/30 backdrop-blur-sm">
      <div class="bg-white rounded-2xl shadow-xl border border-black/[0.06] w-full max-w-lg mx-4 flex flex-col max-h-[90vh]">
        <%!-- Header --%>
        <div class="px-6 py-5 border-b border-black/[0.06] bg-[#fafafa] rounded-t-2xl flex items-center justify-between shrink-0">
          <div>
            <h3 class="font-mono text-[0.9rem] font-bold text-black">Share with People & Teams</h3>
            <p class="font-mono text-[0.72rem] text-black/40 mt-0.5 truncate max-w-xs">
              {@modal_name}
            </p>
            <p
              :if={@share_modal_is_folder}
              class="font-mono text-[0.68rem] zaq-text-accent mt-0.5"
            >
              Permissions will apply to all documents inside this folder
            </p>
            <p
              :if={@share_modal_read_only}
              class="font-mono text-[0.68rem] zaq-text-accent mt-0.5"
            >
              Review imported access
            </p>
          </div>
          <button
            phx-click="close_modal"
            class="p-1.5 hover:bg-black/5 rounded-lg text-black/30 hover:text-black/60 transition-colors cursor-pointer"
          >
            <svg
              class="w-4 h-4"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              viewBox="0 0 24 24"
            >
              <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
            </svg>
          </button>
        </div>

        <div :if={@share_modal_bulk} class="px-6 pt-4 shrink-0 zaq-layout-stack-tight">
          <p class="zaq-text-body-sm" style="color: var(--zaq-text-color-body-secondary)">
            Selected files
          </p>
          <ul
            id="bulk-permission-files"
            class="zaq-share-files zaq-focus-ring"
            aria-label="Selected files"
            tabindex={if length(@share_modal_files) > 5, do: "0"}
          >
            <li :for={file <- @share_modal_files} class="zaq-share-file">
              <img
                :if={file.icon}
                src={file.icon}
                class="w-4 h-4 shrink-0"
                alt=""
                loading="lazy"
                decoding="async"
              />
              <.file_icon
                :if={!file.icon}
                name={file.name}
                class={"w-4 h-4 shrink-0 #{IngestionFileIcon.file_icon_color(file.name)}"}
              />
              <span class="truncate zaq-text-body flex-1" title={file.path}>{file.name}</span>
              <span
                :if={Map.get(file, :access)}
                class="zaq-text-body-sm shrink-0"
                data-testid="bulk-file-access"
              >
                {file_access_label(file.access)}
              </span>
            </li>
          </ul>
        </div>

        <%!-- Scrollable: existing permissions + pending list --%>
        <div id="share-permissions-content" class="px-6 py-5 space-y-4 overflow-y-auto max-h-[40vh]">
          <div
            :if={@share_modal_notice}
            class="px-3 py-3 rounded-xl border border-[var(--zaq-color-accent-border)] zaq-bg-accent-faint"
          >
            <p class="font-mono text-[0.72rem] zaq-text-accent">
              {@share_modal_notice}
            </p>
          </div>

          <%!-- Public access toggle --%>
          <div
            :if={not @share_modal_read_only and not bulk_access_choices?(@share_modal_bulk_access)}
            class="flex items-center justify-between gap-3 px-3 py-3 rounded-xl border border-black/10 bg-[#fafafa]"
            data-testid="public-toggle"
          >
            <div class="flex items-center gap-2.5 min-w-0">
              <svg
                class="w-4 h-4 text-black/40 shrink-0"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
                viewBox="0 0 24 24"
              >
                <circle cx="12" cy="12" r="10" />
                <path
                  stroke-linecap="round"
                  d="M2 12h20M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"
                />
              </svg>
              <div>
                <p class="font-mono text-[0.82rem] text-black/80">Public access</p>
                <p class="font-mono text-[0.68rem] text-black/40">
                  <%= if @share_modal_is_folder do %>
                    All files in this folder are visible to everyone
                  <% else %>
                    <%= cond do %>
                      <% @share_modal_bulk_access -> %>
                        {public_access_label(@share_modal_bulk_access)}
                      <% @share_modal_bulk -> %>
                        Add public access to every selected file
                      <% true -> %>
                        Anyone can view this document
                    <% end %>
                  <% end %>
                </p>
              </div>
            </div>
            <button
              phx-click="toggle_public"
              class={[
                "relative inline-flex h-5 w-9 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors duration-200 focus:outline-none",
                if(@share_modal_is_public or @share_modal_public_inherited?,
                  do: "bg-[var(--zaq-color-accent)]",
                  else: "bg-black/20"
                )
              ]}
              role="switch"
              aria-checked={to_string(@share_modal_is_public or @share_modal_public_inherited?)}
              disabled={@share_modal_public_inherited?}
            >
              <span class={[
                "pointer-events-none inline-block h-4 w-4 rounded-full bg-white shadow transform transition-transform duration-200",
                if(@share_modal_is_public or @share_modal_public_inherited?,
                  do: "translate-x-4",
                  else: "translate-x-0"
                )
              ]} />
            </button>
            <span
              :if={@share_modal_public_inherited?}
              class="font-mono text-[0.65rem] text-black/35 shrink-0"
            >
              inherited
            </span>
          </div>

          <form
            :if={not @share_modal_read_only and bulk_access_choices?(@share_modal_bulk_access)}
            id="bulk-public-access-form"
            phx-change="set_bulk_public_access"
          >
            <fieldset class="zaq-layout-stack-tight">
              <legend class="zaq-text-body">Public access</legend>
              <p id="bulk-public-access-status" class="zaq-text-body-sm">
                {public_access_label(@share_modal_bulk_access)}
              </p>
              <label
                :for={
                  {value, label} <- [
                    keep: "Keep existing access",
                    make_public: "Make all selected files public",
                    remove_public: "Remove public access granted on these files"
                  ]
                }
                class="zaq-layout-inline zaq-text-body-sm"
              >
                <input
                  type="radio"
                  name="value"
                  value={value}
                  checked={@share_modal_public_change == value}
                  disabled={
                    (value != :keep and @share_modal_bulk_access.unknown_count > 0) or
                      (value == :remove_public and @share_modal_bulk_access.direct_count == 0)
                  }
                  aria-describedby="bulk-public-access-status bulk-public-preview"
                  class="accent-[var(--zaq-color-accent)] shrink-0"
                />
                {label}
              </label>
            </fieldset>
          </form>

          <div
            :if={not @share_modal_read_only and @share_modal_bulk_access}
            class="zaq-layout-stack-tight zaq-text-body-sm"
          >
            <p id="bulk-public-preview" aria-live="polite">
              {public_change_preview(@share_modal_bulk_access, @share_modal_public_change)}
            </p>
            <p :if={@share_modal_bulk_access.inherited_count > 0}>
              Public access inherited from a folder: {@share_modal_bulk_access.inherited_count} file(s).
              That access stays unchanged and must be managed on the folder.
            </p>
            <button
              :if={@share_modal_bulk_access.unknown_count > 0}
              type="button"
              phx-click="refresh_bulk_permissions"
              class="zaq-btn zaq-btn-tertiary zaq-btn-text_label-default"
            >
              Refresh permissions
            </button>
          </div>
          <section
            id={
              if @share_modal_bulk_access,
                do: "bulk-shared-permissions",
                else: "share-people-and-teams"
            }
            class="zaq-layout-stack-tight"
          >
            <h4 class="zaq-text-body">People &amp; teams</h4>
            <form
              id="share-permission-search-form"
              phx-change="search_share_permissions"
              phx-submit="search_share_permissions"
            >
              <label for="share-permission-search" class="sr-only">Search people &amp; teams</label>
              <input
                id="share-permission-search"
                type="search"
                name="query"
                value={@share_modal_search}
                placeholder="Find people or teams by name or email…"
                phx-debounce="150"
                class="zaq-control-text w-full"
                aria-controls="share-permissions-content"
              />
            </form>
            <p :if={@share_modal_bulk_access} class="zaq-text-body-sm">
              Unchanged permissions are preserved.
            </p>
            <p
              :if={@share_modal_bulk_access && @share_modal_bulk_access.unknown_count > 0}
              class="zaq-text-body-sm"
            >
              Sharing is unknown for {@share_modal_bulk_access.unknown_count} file(s).
              Counts below include only verified access. Refresh permissions to check again.
            </p>
            <p
              :if={
                not is_nil(@share_modal_bulk_access) and @visible_sharing == [] and
                  @share_modal_search == ""
              }
              class="zaq-text-body-sm"
            >
              Find a person or team above to share these files.
            </p>
            <div
              :for={row <- @visible_sharing}
              id={"bulk-recipient-#{row.type}-#{row.id}"}
              class="rounded-xl border p-3 zaq-layout-stack-tight"
              style="border-color: var(--zaq-border-color-default)"
              data-principal={row.key}
              data-editing={to_string(@share_modal_expanded_target == row.key)}
            >
              <div class="flex items-start justify-between gap-2">
                <span
                  class="w-8 h-8 shrink-0 rounded-full zaq-bg-accent-soft inline-flex items-center justify-center"
                  aria-hidden="true"
                >
                  <.icon
                    name={if row.type == :team, do: "hero-user-group", else: "hero-user"}
                    class="w-4 h-4 zaq-text-accent"
                  />
                </span>
                <div class="min-w-0 flex-1">
                  <p class="zaq-text-body break-words">{row.name}</p>
                  <p class="zaq-text-body-sm" data-testid="recipient-access-summary">
                    {compact_access_summary(@share_modal_bulk_access, row)}
                  </p>
                </div>
                <button
                  :if={not @share_modal_read_only}
                  type="button"
                  phx-click={
                    if @share_modal_expanded_target == row.key,
                      do: "close_permission_editor",
                      else: "add_permission_target"
                  }
                  value={row.key}
                  phx-value-edit="true"
                  class="zaq-btn zaq-btn-tertiary zaq-btn-text_label-default shrink-0"
                >
                  {if @share_modal_expanded_target == row.key, do: "Done", else: "Edit"}
                </button>
              </div>
              <p
                :if={Enum.any?(row.rights, &(&1.inherited_count > 0))}
                class="zaq-text-body-sm zaq-layout-inline-compact"
              >
                <.icon name="hero-lock-closed" class="w-3 h-3" /> Includes inherited access
              </p>
              <details :if={row.rights != []} class="zaq-text-body-sm">
                <summary class="cursor-pointer">Access details</summary>
                <p>Access on {row.file_count} of {@share_modal_bulk_access.total} files</p>
                <p
                  :for={right <- row.rights}
                  class="zaq-text-body-sm"
                >
                  {shared_right_status(@share_modal_bulk_access, right)}
                </p>
              </details>
              <div
                :if={
                  row.entry && @share_modal_expanded_target == row.key && not @share_modal_read_only
                }
                id={"bulk-permission-editor-#{row.index}"}
                phx-mounted={JS.focus(to: "#bulk-right-#{row.index}-read-trigger")}
              >
                <.permission_rights
                  entry={row.entry}
                  index={row.index}
                  access={@share_modal_bulk_access}
                />
              </div>
              <div :if={row.entry} class="zaq-layout-stack-tight">
                <p
                  :for={right <- ~w(read write update delete)}
                  :if={right_mode(row.entry, right) != :keep}
                  id={"bulk-right-preview-#{row.index}-#{right}"}
                  class="zaq-text-body-sm"
                  aria-live="polite"
                >
                  Pending: {shared_change_preview(@share_modal_bulk_access, row.entry, right)}
                </p>
                <button
                  :if={not @share_modal_read_only}
                  type="button"
                  phx-click="remove_pending"
                  phx-value-index={row.index}
                  phx-value-target={row.key}
                  aria-label={"Undo pending changes for #{row.name}"}
                  class="zaq-btn zaq-btn-ghost zaq-btn-text_label-default self-start"
                >
                  Undo
                </button>
              </div>
            </div>
            <div
              :if={
                @share_modal_bulk_access && @share_modal_search != "" && not @share_modal_read_only
              }
              id="share-directory-results"
              class="zaq-layout-stack-tight"
            >
              <p :if={@directory_targets != []} class="zaq-text-body-sm">
                People &amp; teams you can add
              </p>
              <div
                :for={option <- @directory_targets}
                class="flex items-center justify-between gap-2 rounded-lg border p-2"
                style="border-color: var(--zaq-border-color-default)"
                data-directory-target={elem(option, 1)}
              >
                <span class="zaq-text-body-sm min-w-0 break-words">{elem(option, 0)}</span>
                <button
                  type="button"
                  phx-click="add_permission_target"
                  value={elem(option, 1)}
                  disabled={tuple_size(option) == 4 and elem(option, 3) == true}
                  class="zaq-btn zaq-btn-secondary zaq-btn-text_label-default shrink-0"
                >Add</button>
              </div>
            </div>
          </section>
          <p
            :if={
              @share_modal_search != "" and @visible_permissions == [] and
                not Enum.any?(
                  @visible_sharing,
                  &share_matches?(&1.name, String.downcase(String.trim(@share_modal_search)))
                ) and
                (is_nil(@share_modal_bulk_access) or @directory_targets == [])
            }
            id="share-search-empty"
            class="zaq-text-body-sm"
            role="status"
          >
            No matching people or teams. Pending edits remain available.
          </p>
          <%!-- Existing permissions --%>
          <div :if={@visible_permissions != []} id="current-share-permissions">
            <p class="font-mono text-[0.72rem] text-black/40 mb-2 uppercase tracking-wide">
              Current permissions
            </p>
            <div class="space-y-2">
              <div
                :for={perm <- @visible_permissions}
                class="flex items-center justify-between gap-3 px-3 py-2 rounded-xl border border-black/10 bg-[#fafafa]"
              >
                <div class="flex-1 min-w-0">
                  <span class="font-mono text-[0.82rem] text-black/80 truncate block">
                    {permission_name(perm)}
                  </span>
                  <div class="flex gap-1 mt-1">
                    <span
                      :for={right <- perm.access_rights}
                      class="font-mono text-[0.65rem] px-1.5 py-0.5 rounded zaq-bg-accent-soft zaq-text-accent"
                    >
                      {right}
                    </span>
                  </div>
                </div>
                <button
                  :if={
                    not @share_modal_read_only and not @share_modal_bulk and
                      not Map.get(perm, :inherited?, false)
                  }
                  phx-click="remove_permission"
                  phx-value-id={perm.id}
                  class="text-black/20 hover:text-red-400 transition-colors shrink-0"
                >
                  <svg
                    class="w-4 h-4"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2"
                    viewBox="0 0 24 24"
                  >
                    <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
                  </svg>
                </button>
                <span
                  :if={Map.get(perm, :inherited?, false)}
                  class="font-mono text-[0.65rem] text-black/35 shrink-0"
                >
                  inherited
                </span>
              </div>
            </div>
          </div>

          <%!-- Pending list --%>
          <div :if={
            not @share_modal_read_only and @share_modal_pending != [] and
              is_nil(@share_modal_bulk_access)
          }>
            <p class="font-mono text-[0.72rem] text-black/40 mb-2 uppercase tracking-wide">
              To be added
            </p>
            <div class="space-y-3">
              <div
                :for={{entry, idx} <- Enum.with_index(@share_modal_pending)}
                class="px-3 py-3 rounded-xl border border-[var(--zaq-color-accent)] zaq-bg-accent-faint"
              >
                <div class="flex items-center justify-between mb-2">
                  <span class="font-mono text-[0.82rem] text-black/80 truncate">{entry.name}</span>
                  <button
                    phx-click="remove_pending"
                    phx-value-index={idx}
                    class="text-black/20 hover:text-red-400 transition-colors"
                  >
                    <svg
                      class="w-3.5 h-3.5"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2"
                      viewBox="0 0 24 24"
                    >
                      <path stroke-linecap="round" stroke-linejoin="round" d="M6 18L18 6M6 6l12 12" />
                    </svg>
                  </button>
                </div>
                <.permission_rights entry={entry} index={idx} />
              </div>
            </div>
          </div>
        </div>

        <%!-- Add target — outside scroll so dropdown overflows freely --%>
        <p
          :if={@share_modal_bulk_access && @modal_error}
          id="share-save-error"
          role="alert"
          class="px-6 pb-4 zaq-text-body-sm max-h-24 overflow-y-auto shrink-0"
          style="color: var(--zaq-text-color-body-danger)"
        >
          {@modal_error}
        </p>
        <div
          :if={not @share_modal_read_only and is_nil(@share_modal_bulk_access)}
          class="px-6 pb-4 shrink-0"
        >
          <p class="font-mono text-[0.72rem] text-black/40 mb-2 uppercase tracking-wide">
            Add person or team
          </p>
          <form id="share-add-permission-target-form" phx-change="add_permission_target">
            <.searchable_select
              id="share-target-select"
              name="value"
              value=""
              options={@visible_targets}
              placeholder="Search people or teams…"
              empty_label="Choose a person or team…"
            />
          </form>
          <p :if={@visible_targets == []} class="zaq-text-body-sm mt-2" role="status">
            {if @share_modal_search == "",
              do: "No more people or teams to add.",
              else: "No matching people or teams to add."}
          </p>
          <p :if={@modal_error} class="font-mono text-[0.72rem] text-red-500 mt-2">{@modal_error}</p>
        </div>

        <%!-- Footer --%>
        <div class="px-6 py-4 bg-[#fafafa] border-t border-black/[0.06] rounded-b-2xl flex flex-wrap items-center justify-end gap-2 shrink-0">
          <p
            :if={not is_nil(@share_modal_bulk_access) and not @share_modal_read_only}
            id="share-pending-count"
            class="zaq-text-body-sm mr-auto w-full sm:w-auto"
            aria-live="polite"
          >
            {if @pending_count == 1, do: "1 pending change", else: "#{@pending_count} pending changes"} · {@share_modal_bulk_access.total} files
          </p>
          <button
            phx-click="close_modal"
            class="font-mono text-[0.78rem] px-4 py-2 rounded-xl text-black/50 hover:bg-black/5 transition-colors"
          >
            Cancel
          </button>
          <button
            :if={not @share_modal_read_only}
            phx-click="confirm_share"
            class="font-mono text-[0.78rem] font-semibold px-5 py-2 rounded-xl bg-[var(--zaq-color-accent)] text-white hover:bg-[var(--zaq-color-accent-hover)] shadow-sm shadow-[var(--zaq-color-accent-border)] transition-all disabled:opacity-40"
            disabled={
              if(@share_modal_bulk_access,
                do: not pending_changes?(@share_modal_pending),
                else: @share_modal_pending == []
              ) and not @share_modal_removed? and
                if(@share_modal_bulk and not is_nil(@share_modal_bulk_access),
                  do: @share_modal_public_change == :keep,
                  else: @share_modal_is_public == @share_modal_original_is_public
                )
            }
          >
            {cond do
              @share_modal_bulk_access -> "Save changes"
              @share_modal_bulk -> "Add Permissions"
              true -> "Save Permissions"
            end}
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp share_matches?(name, query), do: String.contains?(String.downcase(name), query)

  defp permission_name(%{person: person}) when not is_nil(person),
    do: "#{person.full_name} (#{person.email})"

  defp permission_name(permission), do: "team: #{permission.team && permission.team.name}"

  attr :entry, :map, required: true
  attr :index, :integer, required: true
  attr :access, :map, default: nil

  defp permission_rights(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-1.5">
      <label
        :for={right <- ~w(read write update delete)}
        :if={is_nil(@access)}
        class={permission_chip_classes(@entry, right, @access)}
      >
        <input
          type="checkbox"
          checked={right in @entry.access_rights}
          phx-click="toggle_permission_right"
          phx-value-index={@index}
          phx-value-right={right}
          class="hidden"
        />
        {right}
      </label>
      <form
        :for={right <- ~w(read write update delete)}
        :if={@access}
        id={"bulk-permission-right-#{@index}-#{right}"}
        phx-change="set_bulk_permission_right"
        class="inline-flex"
      >
        <input type="hidden" name="index" value={@index} />
        <input type="hidden" name="right" value={right} />
        <input type="hidden" name="target" value={"#{@entry.type}:#{@entry.id}"} />
        <.searchable_select
          id={"bulk-right-#{@index}-#{right}"}
          name="value"
          value={right_mode(@entry, right)}
          searchable={false}
          options={[
            {"Keep existing access", "keep", nil, false},
            {"Add to all selected files", "add", nil, false},
            {"Remove file-level access", "remove", nil,
             @access.unknown_count == 0 and pending_right(@access, @entry, right).direct_count == 0}
          ]}
          trigger_class={permission_chip_classes(@entry, right, @access)}
          data-mode={right_mode(@entry, right)}
          title={shared_right_status(@access, pending_right(@access, @entry, right))}
        >
          <:trigger>
            <span>{right}</span>
            <span class="zaq-text-caption">
              {if @access.unknown_count > 0,
                do: "?",
                else: "#{pending_right(@access, @entry, right).count}/#{@access.total}"}
            </span>
            <span :if={right_mode(@entry, right) != :keep} class="zaq-text-caption">
              {right_mode_label(right_mode(@entry, right))}
            </span>
          </:trigger>
        </.searchable_select>
      </form>
    </div>
    """
  end

  defp permission_chip_classes(entry, right, access) do
    [
      "flex items-center gap-1.5 px-2 py-1 rounded-lg border cursor-pointer transition-all select-none text-[0.72rem] font-mono",
      cond do
        access && right_mode(entry, right) == :remove ->
          "border-[var(--zaq-border-color-danger)] text-[var(--zaq-text-color-body-danger)] bg-[var(--zaq-surface-color-danger)]"

        right in entry.access_rights ->
          "border-[var(--zaq-color-accent)] zaq-bg-accent-soft zaq-text-accent"

        true ->
          "border-black/10 bg-white text-black/40 hover:border-black/20"
      end
    ]
  end

  defp right_mode_label(:keep), do: "Keep"
  defp right_mode_label(:add), do: "+ Add"
  defp right_mode_label(:remove), do: "− Remove"

  defp bulk_recipient_rows(nil, _pending), do: []

  defp bulk_recipient_rows(access, pending) do
    pending_by_key =
      Map.new(Enum.with_index(pending), fn {entry, index} ->
        {"#{entry.type}:#{entry.id}", {entry, index}}
      end)

    observed = bulk_sharing(access)
    observed_keys = MapSet.new(observed, &"#{&1.type}:#{&1.id}")

    added =
      Enum.reject(pending, &MapSet.member?(observed_keys, "#{&1.type}:#{&1.id}"))
      |> Enum.map(&Map.merge(&1, %{file_count: 0, rights: []}))

    Enum.map(observed ++ added, fn principal ->
      key = "#{principal.type}:#{principal.id}"
      {entry, index} = Map.get(pending_by_key, key, {nil, nil})
      Map.merge(principal, %{key: key, entry: entry, index: index})
    end)
  end

  defp compact_access_summary(%{unknown_count: count}, _row) when count > 0,
    do: "Access not fully verified"

  defp compact_access_summary(%{total: total}, row) when is_integer(total) do
    case Enum.filter(row.rights, fn %{count: count} -> is_integer(count) and count > 0 end) do
      [] ->
        "Not shared on these files"

      [%{count: count} = right] when is_integer(count) ->
        "#{String.capitalize(right.right)} on #{count} of #{total} files" <>
          if(count < total, do: " · Mixed", else: " · All")

      rights ->
        Enum.map_join(
          rights,
          " · ",
          &"#{String.capitalize(&1.right)} #{&1.count}/#{total}"
        )
    end
  end

  defp pending_entry_changes?(nil), do: false
  defp pending_entry_changes?(entry), do: pending_changes?([entry])

  defp pending_change_count(pending),
    do:
      Enum.reduce(pending, 0, fn entry, total ->
        total + length(Enum.uniq(entry.access_rights ++ Map.get(entry, :remove_rights, [])))
      end)

  defp bulk_sharing(nil), do: []
  defp bulk_sharing(access), do: Map.get(access, :sharing, [])

  defp pending_changes?(pending),
    do: Enum.any?(pending, &(&1.access_rights != [] or Map.get(&1, :remove_rights, []) != []))

  defp pending_right(access, entry, right) do
    principal = Enum.find(bulk_sharing(access), &(&1.type == entry.type and &1.id == entry.id))

    (principal && Enum.find(principal.rights, &(&1.right == right))) ||
      %{right: right, count: 0, direct_count: 0, inherited_count: 0}
  end

  defp shared_right_status(access, right) do
    state =
      cond do
        access.unknown_count > 0 -> "Unknown"
        right.count > 0 and right.count < access.total -> "Mixed"
        right.count == access.total -> "All"
        true -> "None"
      end

    "#{right.right}: #{state} — #{right.count} of #{access.total} files " <>
      "(#{right.direct_count} file-level, #{right.inherited_count} inherited)"
  end

  defp right_mode(entry, right) do
    cond do
      right in entry.access_rights -> :add
      right in Map.get(entry, :remove_rights, []) -> :remove
      true -> :keep
    end
  end

  defp shared_change_preview(access, entry, right) do
    counts = pending_right(access, entry, right)

    case {right_mode(entry, right), access.unknown_count} do
      {:keep, _} ->
        "#{right} will stay unchanged."

      {_, unknown} when unknown > 0 ->
        "Access will be checked again for each file before saving."

      {:add, _} ->
        "#{String.capitalize(right)}: #{counts.count}/#{access.total} → #{access.total}/#{access.total} files. " <>
          "Add #{right} on #{access.total - counts.count} file(s); #{counts.count} already have it."

      {:remove, _} ->
        "#{String.capitalize(right)}: #{counts.count}/#{access.total} → #{counts.inherited_count}/#{access.total} files. " <>
          "Remove file-level #{right} on #{counts.direct_count} file(s); inherited access on #{counts.inherited_count} file(s) stays unchanged."
    end
  end

  defp bulk_access_choices?(%{state: state}) when state in [:mixed, :unknown], do: true
  defp bulk_access_choices?(_access), do: false

  defp file_access_label(%{error: _reason}), do: "Unknown"
  defp file_access_label(%{inherited_public?: true}), do: "Public · inherited"
  defp file_access_label(%{public?: true}), do: "Public"
  defp file_access_label(_access), do: "Not public"

  defp public_access_label(%{state: :unknown} = access),
    do: "Public access unknown for #{access.unknown_count} of #{access.total} files."

  defp public_access_label(%{state: :mixed} = access),
    do: "Mixed — #{access.public_count} of #{access.total} files are public."

  defp public_access_label(access),
    do: "#{access.public_count} of #{access.total} files are public."

  defp public_change_preview(_access, :keep), do: "Public access will stay unchanged."

  defp public_change_preview(%{unknown_count: count}, _change) when count > 0,
    do: "Public access must be checked again before this change can be applied."

  defp public_change_preview(access, :make_public),
    do:
      "Make #{access.total - access.public_count} file(s) public; #{access.public_count} already public."

  defp public_change_preview(access, :remove_public),
    do:
      "Remove file-level public access from #{access.direct_count} file(s). Person and team changes are controlled separately below."
end
