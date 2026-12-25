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
    Button,
    FieldHint,
    Input,
    SecretInput,
    StatusPill,
    Switch,
    Table
  }

  alias ZaqWeb.Components.IconRegistry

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
  attr :uploads, :map, default: %{}
  attr :secret_revision, :integer, default: 0
  attr :field_errors, :map, default: %{}
  attr :ordinary_edits, :map, default: %{}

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
        :uploads,
        :secret_revision,
        :field_errors,
        :ordinary_edits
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
      {"zaq.button.destructive", 1} => &button_node(&1, :secondary, true)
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
    assigns = assign(assigns, :class, class)

    ~H"""
    <div id={@dom_id} class={@class}>
      <.region name="body" node={@node} context={@context} />
    </div>
    """
  end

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
    <dl id={@dom_id} class="zaq-layout-stack-tight">
      <div :for={id <- children(@node, "body")} class="zaq-layout-inline">
        <dt class="zaq-text-body-sm">{@context.view.graph.nodes[id].node.content.label}</dt>
        <dd><.render_node context={Map.put(@context, :hide_label?, true)} node_id={id} /></dd>
      </div>
    </dl>
    """
  end

  defp accordion(assigns) do
    [header] = children(assigns.node, "header")
    assigns = assign(assigns, :header, assigns.context.view.graph.nodes[header].node)

    ~H"""
    <details id={@dom_id}>
      <summary id={node_id(@context.id, @header.node_id)} class="zaq-text-h3">
        {@header.content.text}
      </summary>
      <div class="zaq-layout-stack-tight">
        <.region name="body" node={@node} context={@context} />
      </div>
    </details>
    """
  end

  defp text(assigns) do
    ~H"""
    <span id={@dom_id} class="zaq-text-body">
      <.scalar_label content={@node.content} context={@context} />
      {scalar(@node.content, @context.timezone)}
    </span>
    """
  end

  defp heading(assigns) do
    ~H"""
    <h2 id={@dom_id} class="zaq-text-h2">{@node.content.text}</h2>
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
      kind={notice_tone(@node.content.tone)}
      message={@node.content.text}
      auto_dismiss={false}
      dismissible={false}
    />
    """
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
    ~H"""
    <div class="zaq-layout-stack-tight">
      <Table.table id={@dom_id} scrollable>
        <:caption :if={@node.content}>{@node.content.label}</:caption>
        <:head>
          <.region name="header" node={@node} context={%{@context | header?: true}} />
        </:head>
        <:body><.region name="body" node={@node} context={@context} /></:body>
      </Table.table>
      <.region name="footer" node={@node} context={@context} />
    </div>
    """
  end

  defp table_row_node(assigns) do
    ~H"""
    <%= if @context.header? do %>
      <Table.table_head_row>
        <Table.table_cell :for={id <- children(@node, "cells")} element={:th}>
          <span id={node_id(@context.id, id)}>{@context.view.graph.nodes[id].node.content.text}</span>
        </Table.table_cell>
      </Table.table_head_row>
    <% else %>
      <Table.table_row id={@dom_id}>
        <Table.table_cell :for={id <- children(@node, "cells")}>
          <.render_node context={@context} node_id={id} />
        </Table.table_cell>
      </Table.table_row>
    <% end %>
    """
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
        disabled?: assigns.context.blocked || spent?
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

  defp form_node(assigns) do
    mode = assigns.context.view.forms[assigns.node.node_id].submit
    assigns = assign(assigns, file?: mode == :FORM_FILE)

    ~H"""
    <.form
      for={%{}}
      id={@dom_id}
      class="zaq-layout-stack"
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

  defp checkbox_field(assigns) do
    ~H"""
    <div class="zaq-layout-stack-tight">
      <.checkbox
        id={@dom_id}
        name={"fields[#{@node.node_id}]"}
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
      name={"fields[#{@node.node_id}]"}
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
    namespace = if protected?, do: "protected_secret", else: "fields"
    revision = assigns.context.secret_revision

    assigns =
      assign(assigns,
        type: type,
        protected?: protected?,
        input_id: if(protected?, do: "#{assigns.dom_id}-value-#{revision}", else: assigns.dom_id),
        name: "#{namespace}[#{assigns.node.node_id}]",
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
    name = upload_name(assigns.context.id, assigns.node.node_id, assigns.context.token)
    assigns = assign(assigns, :upload, Map.fetch!(assigns.context.uploads, name))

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
        name={"fields[#{@node.node_id}]"}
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
        name={"fields[#{@node.node_id}]"}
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
    assigns =
      assign(assigns,
        name: "fields[#{assigns.node.node_id}][]",
        selected: selected_ids(assigns.node.binding),
        options: choice_options(assigns.node.binding)
      )

    ~H"""
    <div class="zaq-field-row-block">
      <label for={@dom_id} class="zaq-field-label-uppercase zaq-text-caption">
        {@node.content.label}
      </label>
      <input type="hidden" name={@name} value="" disabled={@context.blocked} />
      <select
        id={@dom_id}
        name={@name}
        class="zaq-control-text"
        size={min(length(@options), 5)}
        multiple
        disabled={@context.blocked}
        required={@node.binding.required == true or (@node.binding.min_selected || 0) > 0}
      >
        <option :for={{label, id} <- @options} value={id} selected={id in @selected}>{label}</option>
      </select>
      <FieldHint.field_messages
        errors={Map.get(@context.field_errors, @node.node_id, [])}
        hint={@node.content.hint}
      />
    </div>
    """
  end

  defp choice_options(binding) do
    for %{id: id, value: %{value: {:string_value, label}}} <- binding.options, do: {label, id}
  end

  defp selected_ids(%{initial: %{value: {:selection, %{option_ids: ids}}}}), do: ids
  defp selected_ids(_binding), do: []

  defp choice_field(assigns, segmented?) do
    selected = List.first(selected_ids(assigns.node.binding))
    assigns = assign(assigns, selected: selected, segmented?: segmented?)

    ~H"""
    <fieldset
      id={@dom_id}
      disabled={@context.blocked}
      aria-describedby={if(@node.content.hint, do: "#{@dom_id}-hint")}
    >
      <legend class="zaq-text-body-sm">{@node.content.label}</legend>
      <div class={if(@segmented?, do: "zaq-toggle-group flex-wrap", else: "zaq-layout-stack-tight")}>
        <label
          :for={%{id: id, value: %{value: {:string_value, label}}} <- @node.binding.options}
          class={
            if(@segmented?,
              do: "zaq-toggle-segment zaq-toggle-segment--text-only zaq-text-body-sm",
              else: "zaq-checkbox-label zaq-text-body-sm"
            )
          }
        >
          <input
            type="radio"
            class={if(@segmented?, do: "sr-only")}
            name={"fields[#{@node.node_id}]"}
            value={id}
            checked={id == @selected}
            required={@node.binding.required == true}
          />
          {label}
        </label>
      </div>
      <FieldHint.field_messages
        errors={Map.get(@context.field_errors, @node.node_id, [])}
        hint={@node.content.hint}
        hint_id={"#{@dom_id}-hint"}
      />
    </fieldset>
    """
  end

  defp node_event(event, context, id) do
    JS.push(event, target: context.target, value: %{node: id, view: context.token})
  end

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

  defp notice_tone(:WARNING), do: :warning
  defp notice_tone(:ERROR), do: :error
  defp notice_tone(_tone), do: :info
end
