defmodule ZaqWeb.Components.ExtensionUI.Renderer do
  @moduledoc """
  Renders validated extension graphs with local Back Office components. The
  native bindings are the source of the renderer offers sent to Gateway.
  """

  use ZaqWeb, :html

  import ZaqWeb.Components.DesignSystem.CardShell, only: [card_shell: 1]
  import ZaqWeb.Components.DesignSystem.Checkbox, only: [checkbox: 1]
  import ZaqWeb.Components.DesignSystem.FeedbackBanner, only: [feedback_banner: 1]
  import ZaqWeb.Components.DesignSystem.Link, only: [nav_link: 1]
  import ZaqWeb.Components.SearchableSelect, only: [searchable_select: 1]
  import ZaqWeb.Select, only: [select: 1]

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiVersionedKey
  alias Zaq.Engine.Extension.UI.View

  alias ZaqWeb.Components.DesignSystem.{
    Accordion,
    AddonUpsellCard,
    Button,
    CompactSummary,
    FieldHint,
    FilePicker,
    Input,
    KeyValueList,
    MultiSelect,
    RadioGroup,
    SecretInput,
    StatusPill,
    Switch,
    Table
  }

  alias ZaqWeb.Components.ExtensionUI.{HostTokens, Submission}
  alias ZaqWeb.Components.{IconRegistry, MasterDetailLayout}
  alias ZaqWeb.Helpers.DateFormat

  @icons %{"settings" => {"section", "system"}}

  @doc "Returns the exact renderer profiles with native bindings."
  def offers do
    for {key, version} <- bindings() |> Map.keys() |> Enum.sort() do
      %UiVersionedKey{key: key, version: version}
    end
  end

  @doc "Checks that every selected profile in a validated graph has a native binding."
  def supported?(%View{graph: graph}) do
    bindings = bindings()

    Enum.all?(graph.nodes, fn {_id, entry} ->
      Map.has_key?(bindings, binding_key(entry)) and supported_icon?(entry.node.content)
    end)
  end

  defp supported_icon?(%{icon_key: key}) when is_binary(key), do: Map.has_key?(@icons, key)
  defp supported_icon?(_content), do: true

  attr :view, :map, required: true, doc: "A graph validated by the Engine."
  attr :id, :string, required: true
  attr :token, :string, required: true
  attr :target, :any, required: true
  attr :blocked, :boolean, default: false
  attr :spent, :any, default: nil
  attr :timezone, :string, default: nil
  attr :host_links?, :boolean, default: false
  attr :uploads, :map, default: %{}
  attr :secret_revision, :integer, default: 0
  attr :field_errors, :map, default: %{}
  attr :ordinary_edits, :map, default: %{}
  attr :provider_tables, :map, default: %{}
  attr :card_id, :string, default: nil
  attr :card_link, :map, default: nil
  slot :card_status

  def graph(assigns) do
    context =
      assigns
      |> Map.take([
        :view,
        :id,
        :token,
        :target,
        :blocked,
        :spent,
        :timezone,
        :host_links?,
        :uploads,
        :secret_revision,
        :field_errors,
        :ordinary_edits,
        :provider_tables,
        :card_id,
        :card_link,
        :card_status
      ])
      |> Map.merge(%{bindings: bindings(), header?: false})

    assigns = assign(assigns, context: context, supported?: supported?(assigns.view))

    ~H"""
    <%= if @supported? do %>
      <.render_node context={@context} node_id={@view.graph.root_id} />
    <% else %>
      <.feedback_banner
        kind={:warning}
        message={gettext("This view needs an unsupported component.")}
        auto_dismiss={false}
        dismissible={false}
      />
    <% end %>
    """
  end

  @doc "Creates a stable DOM ID for a validated node within a host surface."
  def node_id(prefix, id), do: "#{prefix}-node-#{id}"

  @doc "Names an upload for a single installed view so its replacement cannot reuse it."
  def upload_name(prefix, id, token), do: "#{node_id(prefix, id)}-#{token}"

  defp bindings do
    %{
      {"zaq.group.stack", 1} => &layout(&1, "zaq-layout-stack"),
      {"zaq.group.row", 1} => &layout(&1, "zaq-layout-inline"),
      {"zaq.group.grid", 1} => &grid/1,
      {"zaq.group.section", 1} => &section/1,
      {"zaq.group.card", 1} => &card/1,
      {"zaq.group.key-value", 1} => &key_value/1,
      {"zaq.group.table-row", 1} => &table_row_node/1,
      {"zaq.group.pagination", 1} => &layout(&1, "zaq-layout-inline-compact"),
      {"zaq.group.accordion", 1} => &accordion/1,
      {"zaq.display.text", 1} => &text/1,
      {"zaq.display.heading", 1} => &heading/1,
      {"zaq.display.badge", 1} => &badge/1,
      {"zaq.display.notice", 1} => &notice/1,
      {"zaq.inline.host-link", 1} => &host_link/1,
      {"zaq.inline.host-value", 1} => &host_value/1,
      {"zaq.display.icon", 1} => &display_icon/1,
      {"zaq.display.divider", 1} => &divider/1,
      {"zaq.field.text", 1} => &text_field(&1, "text"),
      {"zaq.field.text", 2} => &text_field(&1, "text"),
      {"zaq.field.textarea", 1} => &text_field(&1, "textarea"),
      {"zaq.field.textarea", 2} => &text_field(&1, "textarea"),
      {"zaq.field.number", 1} => &scalar_field(&1, "number"),
      {"zaq.field.date", 1} => &scalar_field(&1, "date"),
      {"zaq.field.checkbox", 1} => &checkbox_field/1,
      {"zaq.field.switch", 1} => &switch_field/1,
      {"zaq.field.password", 1} => &password_field/1,
      {"zaq.field.file", 1} => &file_field/1,
      {"zaq.field.radio", 1} => &choice_field(&1, false),
      {"zaq.field.select", 1} => &select_field(&1, :plain),
      {"zaq.field.searchable-select", 1} => &select_field(&1, :searchable),
      {"zaq.field.multiselect", 1} => &multiselect_field/1,
      {"zaq.field.segmented-radio", 1} => &choice_field(&1, true),
      {"zaq.form.standard", 1} => &form_node/1,
      {"zaq.table.native", 1} => &table_node/1,
      {"zaq.link.named", 1} => &named_link/1,
      {"zaq.button.standard", 1} => &button_node(&1, :secondary, false),
      {"zaq.button.primary", 1} => &button_node(&1, :primary, false),
      {"zaq.button.secondary", 1} => &button_node(&1, :secondary, false),
      {"zaq.button.destructive", 1} => &button_node(&1, :secondary, true),
      {"zaq.button.disabled", 1} => &disabled_button/1,
      {"zaq.button.ghost", 1} => &button_node(&1, :ghost, false),
      {"zaq.button.read-select", 1} => &selection_button(&1, "false"),
      {"zaq.button.read-selected", 1} => &selection_button(&1, "true"),
      {"zaq.display.datetime-seconds", 1} => &datetime_seconds/1,
      {"zaq.display.heading-secondary", 1} => &secondary_heading/1,
      {"zaq.display.heading-minor", 1} => &minor_heading/1,
      {"zaq.display.metric-value", 1} => &metric_value/1,
      {"zaq.display.result-ref", 1} => &passive_result/1,
      {"zaq.field.file-picker", 1} => &file_picker/1,
      {"zaq.form.inline-file", 1} => &inline_file_form/1,
      {"zaq.group.card-muted", 1} => &muted_card/1,
      {"zaq.group.key-value-stacked", 1} => &stacked_values/1,
      {"zaq.group.master-detail", 1} => &master_detail/1,
      {"zaq.group.receipted", 1} => &receipt_body/1,
      {"zaq.group.summary-card", 1} => &compact_summary/1,
      {"zaq.group.upsell-card", 1} => &upsell_card/1,
      {"zaq.table.compact", 1} => &compact_table/1
    }
  end

  defp binding_key(entry), do: {entry.node.renderer_key, entry.profile.version}

  defp render_node(%{context: context, node_id: id} = assigns) do
    entry = Map.fetch!(context.view.graph.nodes, id)
    render = Map.fetch!(context.bindings, binding_key(entry))

    assigns
    |> assign(
      node: node_with_edit(entry.node, context.ordinary_edits),
      dom_id: node_id(context.id, id)
    )
    |> render.()
  end

  defp node_with_edit(node, edits) when is_map_key(edits, node.node_id),
    do: put_in(node.binding.initial, Map.fetch!(edits, node.node_id))

  defp node_with_edit(node, _edits), do: node

  defp region(assigns) do
    ~H"""
    <.render_node :for={id <- children(@node, @name)} context={@context} node_id={id} />
    """
  end

  defp children(node, name) do
    case Enum.find(node.regions, &(&1.name == name)) do
      nil -> []
      region -> region.child_ids
    end
  end

  defp layout(assigns, class) do
    assigns = assign(assigns, :class, layout_class(class, assigns.context))
    assigns = assign(assigns, :context, layout_context(assigns.node, assigns.context))

    ~H"""
    <div id={@dom_id} class={@class}>
      <.region name="body" node={@node} context={@context} />
    </div>
    """
  end

  defp layout_class("zaq-layout-stack", %{compact_cell?: true}), do: "flex flex-col items-start"
  defp layout_class("zaq-layout-stack", %{compact_text?: true}), do: "space-y-1"

  defp layout_class("zaq-layout-inline", %{compact_text?: true}),
    do: "flex flex-wrap items-center gap-2"

  defp layout_class(class, _context), do: class

  defp layout_context(
         %{renderer_key: "zaq.group.row"} = node,
         %{compact_section?: true} = context
       ) do
    with [label, badge] <- children(node, "body"),
         %{node: %{renderer_key: "zaq.display.text", content: %{text: text}}} when is_binary(text) <-
           context.view.graph.nodes[label],
         %{node: %{renderer_key: "zaq.display.badge"}} <- context.view.graph.nodes[badge] do
      Map.put(context, :emphasized_node, label)
    else
      _ordinary_row -> context
    end
  end

  defp layout_context(_node, context), do: context

  defp grid(assigns) do
    class =
      case assigns.node.grid_columns do
        3 -> "grid grid-cols-1 md:grid-cols-3 zaq-layout-grid-gap"
        4 -> "grid grid-cols-1 md:grid-cols-4 zaq-layout-grid-gap"
        _ -> "grid grid-cols-1 md:grid-cols-2 zaq-layout-grid-gap"
      end

    layout(assigns, class)
  end

  defp section(assigns) do
    ~H"""
    <section id={@dom_id} class="zaq-layout-stack">
      <h2 :if={@node.content} class="zaq-text-h2">{@node.content.label}</h2>
      <.region :for={name <- ~w(header body footer)} name={name} node={@node} context={@context} />
    </section>
    """
  end

  defp card(assigns) do
    ~H"""
    <.card_shell id={@dom_id}>
      <:header :if={@node.content || children(@node, "header") != []}>
        <h2 :if={@node.content} class="zaq-text-h2">{@node.content.label}</h2>
        <.region name="header" node={@node} context={@context} />
      </:header>
      <.region name="body" node={@node} context={@context} />
      <:footer :if={children(@node, "footer") != []}>
        <.region name="footer" node={@node} context={@context} />
      </:footer>
    </.card_shell>
    """
  end

  defp key_value(assigns) do
    ~H"""
    <KeyValueList.key_value_list id={@dom_id}>
      <:entry
        :for={id <- children(@node, "body")}
        label={@context.view.graph.nodes[id].node.content.label}
      >
        <.render_node context={Map.put(@context, :hide_label?, true)} node_id={id} />
      </:entry>
    </KeyValueList.key_value_list>
    """
  end

  defp master_detail(assigns) do
    details = children(assigns.node, "detail")
    first = children(assigns.node, "detail-first")
    assigns = assign(assigns, details: details ++ first, detail_first?: first != [])

    ~H"""
    <div id={@dom_id}>
      <MasterDetailLayout.master_detail
        show_detail={@details != []}
        container_class="grid grid-cols-1 items-start gap-4 lg:grid-cols-[minmax(0,1.3fr)_minmax(0,1fr)]"
        master_when_detail_class="min-w-0"
        master_when_no_detail_class="min-w-0 lg:col-span-2"
        detail_class={if(@detail_first?, do: "min-w-0 order-first lg:order-none", else: "min-w-0")}
      >
        <:master><.region node={@node} context={@context} name="master" /></:master>
        <:detail>
          <.render_node :for={id <- @details} context={@context} node_id={id} />
        </:detail>
      </MasterDetailLayout.master_detail>
    </div>
    """
  end

  defp muted_card(assigns) do
    context = Map.put(assigns.context, :compact_text?, true)
    groups = compact_card_body(children(assigns.node, "body"), context.view.graph.nodes)
    assigns = assign(assigns, context: context, groups: groups)

    ~H"""
    <.card_shell id={@dom_id} variant={:muted} class="space-y-3">
      <div
        :if={children(@node, "header") != []}
        class="flex flex-wrap items-center justify-between gap-3"
      >
        <.region name="header" node={@node} context={Map.put(@context, :muted_heading?, true)} />
      </div>
      <%= for {heading, ids} <- @groups do %>
        <%= if heading do %>
          <section aria-labelledby={node_id(@context.id, heading)} class="space-y-2 zaq-text-body-sm">
            <.render_node context={@context} node_id={heading} />
            <div class="space-y-2">
              <.render_node
                :for={id <- ids}
                context={Map.put(@context, :compact_section?, true)}
                node_id={id}
              />
            </div>
          </section>
        <% else %>
          <.render_node :for={id <- ids} context={@context} node_id={id} />
        <% end %>
      <% end %>
      <.region name="footer" node={@node} context={@context} />
    </.card_shell>
    """
  end

  defp compact_card_body(ids, nodes) do
    ids
    |> Enum.reduce([{nil, []}], fn id, [{heading, children} | previous] = groups ->
      case nodes[id].node.renderer_key do
        "zaq.display.heading-minor" -> [{id, []} | groups]
        _body_child -> [{heading, [id | children]} | previous]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn {heading, children} -> {heading, Enum.reverse(children)} end)
  end

  defp stacked_values(assigns) do
    code = children(assigns.node, "code")

    assigns =
      assign(assigns,
        ids: if(code == [], do: children(assigns.node, "body"), else: code),
        code?: code != []
      )

    ~H"""
    <KeyValueList.key_value_list id={@dom_id} variant={if(@code?, do: :justified, else: :stacked)}>
      <:entry :for={id <- @ids} label={@context.view.graph.nodes[id].node.content.label}>
        <code :if={@code?} id={node_id(@context.id, id)}>
          {code_value(@context.view.graph.nodes[id].node.content.value)}
        </code>
        <.render_node :if={!@code?} context={Map.put(@context, :hide_label?, true)} node_id={id} />
      </:entry>
    </KeyValueList.key_value_list>
    """
  end

  defp code_value(%{value: {:date_iso, value}}), do: value

  defp code_value(%{value: {:utc_seconds, value}}),
    do: DateTime.to_iso8601(DateTime.from_unix!(value))

  defp code_value(%{value: {_kind, value}}), do: inspect(value, printable_limit: :infinity)

  defp accordion(assigns) do
    [header] = children(assigns.node, "header")
    assigns = assign(assigns, :header, assigns.context.view.graph.nodes[header].node)

    ~H"""
    <Accordion.accordion
      id={@dom_id}
      summary_id={node_id(@context.id, @header.node_id)}
      label={@header.content.text}
    >
      <.region name="body" node={@node} context={@context} />
    </Accordion.accordion>
    """
  end

  defp text(assigns) do
    assigns =
      assign(
        assigns,
        :emphasized?,
        Map.get(assigns.context, :emphasized_node) == assigns.node.node_id
      )

    ~H"""
    <.dynamic_tag
      tag_name={if(@emphasized?, do: "strong", else: "span")}
      id={@dom_id}
      class={if(!@emphasized?, do: display_text_class(@context))}
    >
      <.scalar_label content={@node.content} context={@context} />
      {scalar(@node.content, @context.timezone)}
    </.dynamic_tag>
    """
  end

  defp display_text_class(%{compact_cell?: true}), do: nil
  defp display_text_class(%{compact_text?: true}), do: "zaq-text-body-sm"
  defp display_text_class(_context), do: "zaq-text-body"

  defp heading(assigns) do
    ~H"""
    <h2
      id={@dom_id}
      class={if(Map.get(@context, :muted_heading?), do: "zaq-text-h3", else: "zaq-text-h2")}
    >
      {@node.content.text}
    </h2>
    """
  end

  defp badge(assigns) do
    ~H"""
    <span id={@dom_id}>
      <.scalar_label content={@node.content} context={@context} />
      <span class={StatusPill.tone_pill_classes(badge_tone(@node.content.tone))}>
        {scalar(@node.content, @context.timezone)}
      </span>
    </span>
    """
  end

  defp secondary_heading(assigns) do
    ~H"""
    <h3 id={@dom_id} class="zaq-text-h4">{@node.content.text}</h3>
    """
  end

  defp minor_heading(assigns) do
    ~H"""
    <h4 id={@dom_id} class="zaq-text-body-sm font-semibold">{@node.content.text}</h4>
    """
  end

  defp datetime_seconds(
         %{node: %{content: %{value: %{value: {:utc_seconds, seconds}}}}} = assigns
       ) do
    datetime = DateTime.from_unix!(seconds)

    value =
      case assigns.context.timezone && DateTime.shift_zone(datetime, assigns.context.timezone) do
        {:ok, local} -> DateFormat.format_datetime_seconds(DateTime.to_naive(local))
        _ -> DateFormat.format_datetime_seconds(datetime)
      end

    assigns = assign(assigns, :value, value)

    ~H"""
    <span id={@dom_id}>
      <.scalar_label content={@node.content} context={@context} />{@value}
    </span>
    """
  end

  defp compact_summary(assigns) do
    [identifier] = children(assigns.node, "identifier")

    assigns =
      assign(assigns, :identifier, assigns.context.view.graph.nodes[identifier].node.content.text)

    assigns = assign(assigns, :card, local_card(assigns))

    ~H"""
    <.card_shell id={@card.id || "#{@dom_id}-card"}>
      <CompactSummary.compact_summary
        id={@dom_id}
        title={@node.content.label}
        identifier={@identifier}
      >
        <:icon><.icon name="hero-check-circle" class="zaq-icon-md" /></:icon>
        <:metric
          :for={id <- children(@node, "metrics")}
          label={@context.view.graph.nodes[id].node.content.label}
          tone={metric_tone(@context.view.graph.nodes[id].node.content.tone)}
        >
          <.render_node context={@context} node_id={id} />
        </:metric>
        <:status>{render_slot(@card.status)}</:status>
        <:action :if={@card.link}>
          <.link
            href={@card.link.href}
            class="block text-center font-mono zaq-text-caption hover:underline"
            style="color: var(--zaq-text-color-body-accent);"
            data-testid={@card.link[:summary_testid]}
          >
            {@card.link.label}
          </.link>
        </:action>
      </CompactSummary.compact_summary>
    </.card_shell>
    """
  end

  defp metric_tone(tone) when tone in [:INFO, :SUCCESS, :WARNING, :ERROR], do: badge_tone(tone)
  defp metric_tone(_tone), do: nil

  defp metric_value(assigns) do
    ~H"""
    <span id={@dom_id}>{scalar(@node.content, @context.timezone)}</span>
    """
  end

  defp upsell_card(assigns) do
    [message] = children(assigns.node, "body")

    assigns =
      assign(assigns, :message, assigns.context.view.graph.nodes[message].node.content.text)

    assigns = assign(assigns, :card, local_card(assigns))

    ~H"""
    <AddonUpsellCard.addon_upsell_card
      id={@card.id || @dom_id}
      title={@node.content.label}
      message={@message}
      link_href={@card.link && @card.link.href}
      link_label={@card.link && @card.link.label}
      link_testid={@card.link && @card.link[:upsell_testid]}
    >
      <:icon><.icon name="hero-exclamation-triangle" class="zaq-icon-md" /></:icon>
      <:status>{render_slot(@card.status)}</:status>
    </AddonUpsellCard.addon_upsell_card>
    """
  end

  defp local_card(%{node: %{node_id: id}, context: %{view: %{graph: %{root_id: id}}} = context}),
    do: %{id: context.card_id, link: context.card_link, status: context.card_status}

  defp local_card(_assigns), do: %{id: nil, link: nil, status: []}

  defp receipt_body(assigns) do
    ~H"""
    <.region name="body" node={@node} context={@context} />
    """
  end

  defp passive_result(assigns), do: ~H""

  defp scalar_label(assigns) do
    ~H"""
    <span :if={@content.label && !Map.get(@context, :hide_label?)}>
      {@content.label}:
    </span>
    """
  end

  defp notice(assigns) do
    ~H"""
    <.feedback_banner
      id={@dom_id}
      kind={banner_tone(@node.content.tone)}
      title={@node.content.label}
      auto_dismiss={false}
      dismissible={false}
    >
      {@node.content.text}<.notice_body
        :for={id <- children(@node, "body")}
        context={@context}
        node_id={id}
      />
      <:actions :if={children(@node, "actions") != []}>
        <.region name="actions" node={@node} context={@context} />
      </:actions>
    </.feedback_banner>
    """
  end

  defp notice_body(%{context: context, node_id: id} = assigns) do
    case Map.fetch!(context.view.graph.nodes, id).node do
      %{renderer_key: "zaq.display.text", content: %{text: text}} ->
        assigns = assign(assigns, :text, text)
        ~H"{@text}"

      _token ->
        render_node(assigns)
    end
  end

  defp host_link(%{node: %{content: %{value: %{value: {:string_value, key}}}}} = assigns) do
    assigns = assign(assigns, :destination, HostTokens.link(key, assigns.context.host_links?))

    ~H"""
    <.nav_link :if={@destination} id={@dom_id} destination={@destination}>
      {@node.content.label}
    </.nav_link>
    <span :if={!@destination}>{@node.content.label}</span>
    """
  end

  defp host_value(
         %{node: %{content: %{value: %{value: {:string_value, key}}} = content}} = assigns
       ) do
    assigns = assign(assigns, :value, HostTokens.value(key) || content.label)
    ~H"{@value}"
  end

  defp display_icon(assigns) do
    {namespace, name} = Map.fetch!(@icons, assigns.node.content.icon_key)
    assigns = assign(assigns, namespace: namespace, name: name)

    ~H"""
    <span id={@dom_id} role="img" aria-label={@node.content.label}>
      <span aria-hidden="true"><IconRegistry.icon
        namespace={@namespace}
        name={@name}
        class="zaq-icon-sm"
      /></span>
    </span>
    """
  end

  defp divider(assigns) do
    ~H"""
    <hr id={@dom_id} />
    """
  end

  defp table_node(assigns) do
    assigns =
      assign(assigns, :provider_table, assigns.context.provider_tables[assigns.node.node_id])

    ~H"""
    <div class="zaq-layout-stack-tight">
      <Table.table id={@dom_id} scrollable>
        <:caption :if={@node.content}>{@node.content.label}</:caption>
        <:head>
          <.region name="header" node={@node} context={%{@context | header?: true}} />
        </:head>
        <:body>
          <%= if @provider_table do %>
            <Table.table_row
              :for={{row, index} <- Enum.with_index(@provider_table.rows)}
              id={"#{@dom_id}-data-#{index}"}
            >
              <Table.table_cell :for={cell <- row}>{provider_cell(cell)}</Table.table_cell>
            </Table.table_row>
          <% else %>
            <.region name="body" node={@node} context={@context} />
          <% end %>
        </:body>
      </Table.table>
      <%= if @provider_table do %>
        <.provider_table_footer table={@provider_table} node_id={@node.node_id} context={@context} />
      <% else %>
        <.region name="footer" node={@node} context={@context} />
      <% end %>
    </div>
    """
  end

  defp provider_table_footer(assigns) do
    ~H"""
    <div aria-live="polite" class="zaq-layout-stack-tight">
      <p :if={@table.status == :loading}>{gettext("Loading rows…")}</p>
      <p :if={@table.status == :ready && @table.rows == []}>{gettext("No rows to display.")}</p>
      <p :if={@table.status == :error}>{gettext("Could not load rows.")}</p>
      <Button.button
        :if={@table.status in [:ready, :error]}
        variant={:tertiary}
        disabled={@context.blocked}
        phx-click={node_event("extension-table", @context, @node_id, %{page: "first"})}
      >
        {if @table.status == :error, do: gettext("Retry read"), else: gettext("Refresh")}
      </Button.button>
      <Button.button
        :if={@table.has_next?}
        variant={:tertiary}
        disabled={@context.blocked}
        phx-click={node_event("extension-table", @context, @node_id, %{page: "next"})}
      >
        {gettext("Next page")}
      </Button.button>
    </div>
    """
  end

  defp provider_cell(true), do: gettext("Yes")
  defp provider_cell(false), do: gettext("No")
  defp provider_cell(value), do: value

  defp table_row_node(assigns) do
    compact? = Map.get(assigns.context, :compact_table?, false)
    cells = children(assigns.node, "cells")

    selected? =
      compact? && Enum.any?(cells, &selected_row_control?(&1, assigns.context.view.graph.nodes))

    assigns = assign(assigns, selected?: selected?, cells: cells, compact?: compact?)

    ~H"""
    <%= if @context.header? do %>
      <Table.table_head_row>
        <Table.table_cell :for={id <- @cells} element={:th}>
          <span id={node_id(@context.id, id)}>{@context.view.graph.nodes[id].node.content.text}</span>
        </Table.table_cell>
      </Table.table_head_row>
    <% else %>
      <Table.table_row id={@dom_id} variant={if(@selected?, do: :selected, else: :default)}>
        <Table.table_cell :for={id <- @cells}>
          <.render_node context={Map.put(@context, :compact_cell?, @compact?)} node_id={id} />
        </Table.table_cell>
      </Table.table_row>
    <% end %>
    """
  end

  defp compact_table(assigns) do
    [header] = children(assigns.node, "header")
    columns = length(children(assigns.context.view.graph.nodes[header].node, "cells"))
    context = Map.merge(assigns.context, %{compact_table?: true, compact_text?: true})
    assigns = assign(assigns, columns: columns, context: context)

    ~H"""
    <Table.table id={@dom_id} wrapper_class="overflow-x-auto">
      <:head><.region name="header" node={@node} context={%{@context | header?: true}} /></:head>
      <:body>
        <Table.table_empty :if={children(@node, "empty") != []} colspan={@columns}>
          <.region name="empty" node={@node} context={@context} />
        </Table.table_empty>
        <.region name="body" node={@node} context={@context} />
      </:body>
    </Table.table>
    <.region name="footer" node={@node} context={@context} />
    """
  end

  defp selected_row_control?(id, nodes) do
    case nodes[id].node do
      %{renderer_key: "zaq.button.read-selected"} ->
        true

      %{regions: regions} ->
        Enum.any?(
          regions,
          &Enum.any?(&1.child_ids, fn child -> selected_row_control?(child, nodes) end)
        )
    end
  end

  defp named_link(assigns) do
    ~H"""
    <.nav_link
      id={@dom_id}
      destination="#"
      external
      stop_propagation={false}
      phx-click={node_event("extension-link", @context, @node.node_id)}
      aria-disabled={@context.blocked}
    >
      {@node.content.label}
    </.nav_link>
    """
  end

  defp button_node(assigns, variant, destructive?) do
    submit? = assigns.node.control.submit in [:FORM_VALUES, :FORM_FILE]
    spent? = assigns.context.spent && MapSet.member?(assigns.context.spent, assigns.node.node_id)

    assigns =
      assign(assigns,
        variant: variant,
        destructive?: destructive?,
        submit?: submit?,
        disabled?:
          assigns.context.blocked || spent? ||
            (submit? and Map.get(assigns.context, :disable_submit?, false))
      )

    ~H"""
    <Button.button
      id={@dom_id}
      variant={@variant}
      danger={@destructive?}
      type={if(@submit?, do: "submit", else: "button")}
      name={if(@submit?, do: "control")}
      value={if(@submit?, do: @node.node_id)}
      disabled={@disabled?}
      phx-click={if(!@submit?, do: node_event("extension-control", @context, @node.node_id))}
    >
      {@node.content.label}
    </Button.button>
    """
  end

  defp selection_button(assigns, pressed) do
    assigns = assign(assigns, :pressed, pressed)

    ~H"""
    <Button.button
      id={@dom_id}
      variant={:tertiary}
      disabled={@context.blocked}
      aria-pressed={@pressed}
      aria-label={@node.content.hint}
      phx-click={node_event("extension-control", @context, @node.node_id)}
    >
      {@node.content.label}
    </Button.button>
    """
  end

  defp disabled_button(assigns) do
    ~H"""
    <Button.button id={@dom_id} variant={:secondary} disabled>{@node.content.label}</Button.button>
    """
  end

  defp form_node(assigns) do
    form = assigns.context.view.forms[assigns.node.node_id]
    rules? = Enum.any?(form.bindings, fn {_, binding} -> binding.wire.rule_messages != [] end)
    namespace = Submission.field_namespace(assigns.context.view, assigns.node.node_id)
    context = Map.put(assigns.context, :field_namespace, namespace)
    assigns = assign(assigns, file?: form.submit == :FORM_FILE, context: context, rules?: rules?)

    ~H"""
    <.form
      for={%{}}
      id={@dom_id}
      class="zaq-layout-stack"
      novalidate={@rules?}
      phx-target={@context.target}
      phx-auto-recover="ignore"
      phx-change={if(@file?, do: node_event("extension-upload-change", @context, @node.node_id))}
      phx-submit={node_event("extension-submit", @context, @node.node_id)}
    >
      <h3 :if={@node.content} class="zaq-text-h3">{@node.content.label}</h3>
      <.region :for={name <- ~w(header body footer)} name={name} node={@node} context={@context} />
    </.form>
    """
  end

  defp inline_file_form(assigns) do
    [picker_id, submit_id] = children(assigns.node, "body")
    upload = upload_for(assigns.context, picker_id)
    entry = List.first(upload.entries)

    context =
      Map.put(
        assigns.context,
        :disable_submit?,
        not match?(%{valid?: true, cancelled?: false}, entry)
      )

    picker = assigns.context.view.graph.nodes[picker_id].node

    remove =
      if entry do
        JS.push("extension-upload-remove",
          target: context.target,
          value: %{node: picker_id, view: context.token, ref: entry.ref}
        )
      end

    assigns =
      assign(assigns,
        picker: picker,
        submit_id: submit_id,
        context: context,
        remove: remove,
        errors:
          Map.get(context.field_errors, picker_id, []) ++
            Enum.map(upload_errors(upload), &upload_error/1),
        entry_errors:
          if(entry, do: Enum.map(upload_errors(upload, entry), &upload_error/1), else: [])
      )

    ~H"""
    <FilePicker.inline_file_form
      id={"#{@dom_id}-layout"}
      form_id={@dom_id}
      heading={@node.content && @node.content.label}
      phx-target={@context.target}
      phx-auto-recover="ignore"
      phx-change={node_event("extension-upload-change", @context, @node.node_id)}
      phx-submit={node_event("extension-submit", @context, @node.node_id)}
    >
      <.render_node context={@context} node_id={@picker.node_id} />
      <.render_node context={@context} node_id={@submit_id} />
      <:feedback>
        <FilePicker.file_feedback
          hint_id={"#{node_id(@context.id, @picker.node_id)}-hint"}
          hint={@picker.content.hint}
          errors={@errors}
          entry_errors={@entry_errors}
          on_remove={@remove}
          disabled={@context.blocked}
        />
      </:feedback>
    </FilePicker.inline_file_form>
    """
  end

  defp checkbox_field(assigns) do
    ~H"""
    <div class="zaq-layout-stack-tight">
      <.checkbox
        id={@dom_id}
        name={provider_field_name(@context, @node.node_id)}
        label={@node.content.label}
        checked={match?(%{value: {:boolean_value, true}}, @node.binding.initial)}
        disabled={@context.blocked}
        errors={Map.get(@context.field_errors, @node.node_id, [])}
        aria-describedby={if(@node.content.hint, do: "#{@dom_id}-hint")}
      />
      <span :if={@node.content.hint} id={"#{@dom_id}-hint"} class="zaq-text-body-sm">
        {@node.content.hint}
      </span>
    </div>
    """
  end

  defp switch_field(assigns) do
    ~H"""
    <Switch.switch
      id={@dom_id}
      name={provider_field_name(@context, @node.node_id)}
      label={@node.content.label}
      description={@node.content.hint}
      layout={:setting_row}
      checked={match?(%{value: {:boolean_value, true}}, @node.binding.initial)}
      disabled={@context.blocked}
      errors={Map.get(@context.field_errors, @node.node_id, [])}
    />
    """
  end

  defp text_field(%{node: %{binding: %{confidential: true}}} = assigns, "text"),
    do: password_field(assigns)

  defp text_field(assigns, type), do: scalar_field(assigns, type)

  defp scalar_field(assigns, type) do
    binding = assigns.node.binding
    protected? = binding.confidential == true
    revision = assigns.context.secret_revision

    assigns =
      assign(assigns,
        type: type,
        protected?: protected?,
        input_id: if(protected?, do: "#{assigns.dom_id}-value-#{revision}", else: assigns.dom_id),
        name:
          if(protected?,
            do: "protected_secret[#{assigns.node.node_id}]",
            else: provider_field_name(assigns.context, assigns.node.node_id)
          ),
        step: input_step(binding.value_kind)
      )

    ~H"""
    <div id={if(@protected?, do: "#{@dom_id}-entry-#{@context.secret_revision}")}>
      <Input.input
        id={@input_id}
        name={@name}
        type={@type}
        label={@node.content.label}
        hint={@node.content.hint}
        hint_id={"#{@input_id}-hint"}
        value={if(!@protected?, do: input_value(@node.binding.initial))}
        min={input_value(@node.binding.minimum)}
        max={input_value(@node.binding.maximum)}
        maxlength={@node.binding.max_utf8_bytes}
        step={@step}
        autocomplete={if(@protected?, do: "off")}
        spellcheck={if(@protected?, do: "false")}
        required={@node.binding.required == true}
        disabled={@context.blocked}
        errors={Map.get(@context.field_errors, @node.node_id, [])}
        aria-describedby={if(@node.content.hint, do: "#{@input_id}-hint")}
      />
      <p :if={@protected?} class="zaq-text-caption">{protected_field_hint()}</p>
    </div>
    """
  end

  defp input_value(nil), do: nil
  defp input_value(%{value: {_tag, value}}), do: value

  defp input_step(:UI_VALUE_KIND_NUMBER), do: "any"
  defp input_step(_kind), do: nil

  defp password_field(assigns) do
    ~H"""
    <div id={"#{@dom_id}-entry-#{@context.secret_revision}"}>
      <SecretInput.secret_input
        id={"#{@dom_id}-value-#{@context.secret_revision}"}
        name={"protected_secret[#{@node.node_id}]"}
        label={@node.content.label}
        hint={@node.content.hint}
        errors={Map.get(@context.field_errors, @node.node_id, [])}
        autocomplete="new-password"
        required={@node.binding.required == true}
        disabled={@context.blocked}
      />
      <p class="zaq-text-caption">{protected_field_hint()}</p>
    </div>
    """
  end

  defp protected_field_hint,
    do: gettext("Sent to ZAQ Gateway when you submit. Never shown here again.")

  defp file_field(assigns) do
    assigns = assign(assigns, :upload, upload_for(assigns.context, assigns.node.node_id))

    ~H"""
    <div class="zaq-layout-stack-tight">
      <label for={@upload.ref} class="zaq-text-body-sm">{@node.content.label}</label>
      <.live_file_input upload={@upload} accept={@node.binding.extension} disabled={@context.blocked} />
      <p :if={@node.content.hint} class="zaq-text-caption">{@node.content.hint}</p>
      <div :for={entry <- @upload.entries} class="zaq-layout-inline">
        <span class="zaq-text-caption">{entry.client_name}</span>
        <Button.button
          variant={:secondary}
          disabled={@context.blocked}
          phx-click={
            JS.push("extension-upload-remove",
              target: @context.target,
              value: %{node: @node.node_id, view: @context.token, ref: entry.ref}
            )
          }
        >
          {gettext("Remove file")}
        </Button.button>
        <p :for={error <- upload_errors(@upload, entry)} class="zaq-field-error" role="alert">
          {upload_error(error)}
        </p>
      </div>
      <p :for={error <- upload_errors(@upload)} class="zaq-field-error" role="alert">
        {upload_error(error)}
      </p>
      <p
        :for={error <- Map.get(@context.field_errors, @node.node_id, [])}
        class="zaq-field-error"
        role="alert"
      >
        {error}
      </p>
    </div>
    """
  end

  defp file_picker(assigns) do
    assigns = assign(assigns, :upload, upload_for(assigns.context, assigns.node.node_id))

    ~H"""
    <FilePicker.file_picker
      id={@dom_id}
      upload={@upload}
      label={@node.content.label}
      prompt={gettext("%{label}…", label: @node.content.label)}
      accept={@node.binding.extension}
      disabled={@context.blocked}
      describedby={if(@node.content.hint, do: "#{@dom_id}-hint")}
    />
    """
  end

  defp upload_for(context, id),
    do: Map.fetch!(context.uploads, upload_name(context.id, id, context.token))

  defp upload_error(:too_many_files), do: gettext("Choose only one file.")
  defp upload_error(:too_large), do: gettext("This file exceeds the allowed size.")
  defp upload_error(:invalid_size), do: gettext("Choose a nonempty file within the size limit.")
  defp upload_error(_error), do: gettext("Choose a file with the requested extension.")

  defp select_field(assigns, variant) do
    assigns =
      assign(assigns,
        variant: variant,
        selected: List.first(selected_ids(assigns.node.binding)),
        options: choice_options(assigns.node.binding),
        errors: Map.get(assigns.context.field_errors, assigns.node.node_id, [])
      )

    ~H"""
    <fieldset disabled={@context.blocked}>
      <.select
        :if={@variant == :plain}
        id={@dom_id}
        name={provider_field_name(@context, @node.node_id)}
        label={@node.content.label}
        value={@selected}
        options={@options}
        prompt={gettext("Select…")}
        errors={@errors}
        hint={@node.content.hint}
      />
      <.searchable_select
        :if={@variant == :searchable}
        id={@dom_id}
        name={provider_field_name(@context, @node.node_id)}
        label={@node.content.label}
        label_position="block"
        value={@selected}
        options={@options}
        placeholder={gettext("Search…")}
        empty_label={gettext("Select…")}
      />
      <FieldHint.field_messages
        :if={@variant == :searchable}
        errors={@errors}
        hint={@node.content.hint}
      />
    </fieldset>
    """
  end

  defp multiselect_field(assigns) do
    ~H"""
    <MultiSelect.multi_select
      id={@dom_id}
      name={provider_field_name(@context, @node.node_id) <> "[]"}
      label={@node.content.label}
      selected={selected_ids(@node.binding)}
      options={choice_options(@node.binding)}
      disabled={@context.blocked}
      required={@node.binding.required == true or (@node.binding.min_selected || 0) > 0}
      errors={Map.get(@context.field_errors, @node.node_id, [])}
      hint={@node.content.hint}
    />
    """
  end

  defp choice_options(binding) do
    for %{id: id, value: %{value: {:string_value, label}}} <- binding.options, do: {label, id}
  end

  defp selected_ids(%{initial: %{value: {:selection, %{option_ids: ids}}}}), do: ids
  defp selected_ids(_binding), do: []

  defp choice_field(assigns, segmented?) do
    assigns = assign(assigns, :variant, if(segmented?, do: :segmented, else: :standard))

    ~H"""
    <RadioGroup.radio_group
      id={@dom_id}
      name={provider_field_name(@context, @node.node_id)}
      label={@node.content.label}
      options={choice_options(@node.binding)}
      selected={List.first(selected_ids(@node.binding))}
      variant={@variant}
      disabled={@context.blocked}
      required={@node.binding.required == true}
      errors={Map.get(@context.field_errors, @node.node_id, [])}
      hint={@node.content.hint}
    />
    """
  end

  defp node_event(event, context, id, values \\ %{}) do
    JS.push(event,
      target: context.target,
      value: Map.merge(values, %{node: id, view: context.token})
    )
  end

  defp provider_field_name(context, id),
    do: "#{Map.get(context, :field_namespace, "fields")}[#{id}]"

  defp scalar(%{value: nil, text: text}, _timezone), do: text
  defp scalar(%{value: %{value: {:boolean_value, true}}}, _timezone), do: gettext("Yes")
  defp scalar(%{value: %{value: {:boolean_value, false}}}, _timezone), do: gettext("No")

  defp scalar(%{value: %{value: {:date_iso, date}}}, _timezone),
    do: format_date(Date.from_iso8601!(date))

  defp scalar(%{value: %{value: {:utc_seconds, seconds}}}, timezone) do
    datetime = DateTime.from_unix!(seconds)

    case timezone && DateTime.shift_zone(datetime, timezone) do
      {:ok, local} -> format_datetime(DateTime.to_naive(local))
      _ -> format_datetime(datetime)
    end
  end

  defp scalar(%{value: %{value: {_kind, value}}}, _timezone), do: to_string(value)

  defp badge_tone(:INFO), do: :accent
  defp badge_tone(:SUCCESS), do: :success
  defp badge_tone(:WARNING), do: :warning
  defp badge_tone(:ERROR), do: :danger
  defp badge_tone(_tone), do: :neutral

  defp banner_tone(:INFO), do: :notice
  defp banner_tone(:NEUTRAL), do: :neutral
  defp banner_tone(tone), do: notice_tone(tone)

  defp notice_tone(:WARNING), do: :warning
  defp notice_tone(:ERROR), do: :error
  defp notice_tone(_tone), do: :info
end
