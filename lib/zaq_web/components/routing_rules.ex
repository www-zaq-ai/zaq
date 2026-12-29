defmodule ZaqWeb.Components.RoutingRules do
  @moduledoc "Exact-scope routing count and independent Back Office rule editor."

  use ZaqWeb, :live_component

  alias Phoenix.LiveView.JS
  alias ZaqWeb.Components.BOModal
  alias ZaqWeb.Components.DesignSystem.{Button, ConditionEditor}
  alias ZaqWeb.Components.SearchableSelect
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.EngineDispatch
  alias ZaqWeb.Select

  @impl true
  def update_many(assigns_sockets) do
    counts =
      assigns_sockets
      |> Enum.group_by(fn {assigns, _socket} -> assigns.current_user end)
      |> Map.new(fn {user, entries} ->
        scopes = entries |> Enum.map(fn {assigns, _} -> assigns.scope end) |> Enum.uniq()
        {user, scope_counts(user, scopes)}
      end)

    Enum.map(assigns_sockets, fn {assigns, socket} ->
      key = {assigns.scope, assigns.current_user.id}
      count = counts |> Map.fetch!(assigns.current_user) |> Map.get(assigns.scope)

      socket
      |> assign(assigns)
      |> assign(
        count: count,
        loaded_scope: key,
        open?: socket.assigns[:loaded_scope] == key and socket.assigns[:open?]
      )
    end)
  end

  defp scope_counts(user, scopes) do
    scopes
    |> Enum.chunk_every(100)
    |> Enum.flat_map(fn batch ->
      case dispatch(user, :get_incoming_message_routing_rules, %{
             operation: :counts,
             scopes: batch
           }) do
        {:ok, rows} -> Enum.map(rows, &{&1.scope, &1.count})
        _ -> []
      end
    end)
    |> Map.new()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="flex flex-wrap items-center gap-2">
      <span class="zaq-text-body-sm">{@label}</span>
      <span :if={is_integer(@count)} aria-live="polite">
        {if @count == 1, do: "1 rule", else: "#{@count} rules"}
      </span>
      <span :if={@count == 0} class="zaq-field-helper">
        {if @scope == %{}, do: "Unconfigured", else: "Uses fallback routing"}
      </span>
      <Button.button
        :if={is_integer(@count)}
        id={"#{@id}-manage"}
        variant={:secondary}
        phx-click={JS.push_focus() |> JS.push("open_rules", target: @myself)}
      >
        Manage rules
      </Button.button>
      <span :if={is_nil(@count)} class="zaq-field-helper">Routing rules unavailable</span>
      <.portal :if={@open?} id={"#{@id}-portal"} target="body">
        <.focus_wrap id={"#{@id}-dialog-focus"}>
          <BOModal.form_dialog
            id={"#{@id}-dialog"}
            title={"Routing rules · #{@label}"}
            cancel_event={JS.push("close_rules", target: @myself) |> JS.pop_focus()}
            phx-mounted={JS.focus_first()}
          >
            <div class="space-y-4">
              <p :if={@error} role="alert" class="zaq-field-error">{@error}</p>
              <p :if={@saved? and is_nil(@error)} role="status" class="zaq-field-helper">
                Routing rules saved.
              </p>
              <p class="zaq-field-helper">
                Rules run in order. If no rule matches, routing checks the next applicable scope.
              </p>
              <.rule_list :if={is_nil(@editing)} {assigns} />
              <.rule_form :if={not is_nil(@editing)} {assigns} />
            </div>
            <:actions>
              <Button.button
                variant={:secondary}
                phx-click={JS.push("close_rules", target: @myself) |> JS.pop_focus()}
              >
                Cancel
              </Button.button>
              <Button.button
                :if={is_nil(@editing) and @revision}
                phx-click="save_rules"
                phx-target={@myself}
              >
                Save rules
              </Button.button>
            </:actions>
          </BOModal.form_dialog>
        </.focus_wrap>
      </.portal>
    </div>
    """
  end

  defp rule_list(assigns) do
    ~H"""
    <div :if={@revision} class="space-y-3">
      <p :if={@draft == []} class="zaq-field-helper">No rules at this scope.</p>
      <ol class="space-y-2">
        <li
          :for={{rule, index} <- Enum.with_index(@draft)}
          class="zaq-card-default flex flex-wrap items-center gap-2 p-3"
        >
          <span class="mr-auto">{index + 1} · {summary(rule)} → {destination(rule, @agents)}</span>
          <Button.button
            variant={:tertiary}
            phx-click="edit_rule"
            phx-target={@myself}
            phx-value-id={index}
          >Edit</Button.button>
          <Button.button
            :if={rule.condition.mode in [:builder, :workflow] and length(@draft) < @rule_limit}
            variant={:tertiary}
            phx-click="duplicate_rule"
            phx-target={@myself}
            phx-value-id={index}
          >
            Duplicate
          </Button.button>
          <Button.button
            :if={index > 0 and conditional?(rule)}
            variant={:tertiary}
            phx-click="move_up"
            phx-target={@myself}
            phx-value-id={index}
            aria-label={"Move rule #{index + 1} up"}
          >
            Up
          </Button.button>
          <Button.button
            variant={:tertiary}
            phx-click="remove_rule"
            phx-target={@myself}
            phx-value-id={index}
            aria-label={"Remove rule #{index + 1}"}
          >
            Remove
          </Button.button>
        </li>
      </ol>
      <Button.button
        :if={length(@draft) < @rule_limit}
        variant={:secondary}
        phx-click="new_rule"
        phx-target={@myself}
      >Add rule</Button.button>
      <div class="space-y-2">
        <Button.button
          variant={:tertiary}
          icon={if(@preview_open?, do: "hero-chevron-up", else: "hero-chevron-down")}
          icon_position={:right}
          phx-click="toggle_preview"
          phx-target={@myself}
          aria-expanded={to_string(@preview_open?)}
          aria-controls={"#{@id}-preview-panel"}
        >
          Preview rules
        </Button.button>
        <div id={"#{@id}-preview-panel"} hidden={not @preview_open?}>
          <.rule_preview :if={@preview_open?} {assigns} />
        </div>
      </div>
    </div>
    """
  end

  defp rule_preview(assigns) do
    available_fields = Map.drop(assigns.fields, Map.keys(assigns.preview_facts))
    facts = Enum.sort_by(assigns.preview_facts, fn {key, _} -> assigns.fields[key].label end)
    assigns = assign(assigns, available_fields: available_fields, facts: facts)

    ~H"""
    <div class="zaq-card-default space-y-3 p-3">
      <p class="zaq-field-helper">
        Try the draft on a sample message. Facts you leave out are treated as unknown.
      </p>
      <form
        id={"#{@id}-preview-form"}
        phx-change="change_preview"
        phx-submit="preview_rules"
        phx-target={@myself}
        class="space-y-3"
      >
        <Select.select
          id={"#{@id}-preview-kind"}
          name="chat"
          label="Message type"
          options={[{"Chat", "true"}, {"Email or web", "false"}]}
          value={@preview_chat}
        />
        <ConditionEditor.field_select
          :if={map_size(@available_fields) > 0}
          id={"#{@id}-preview-field"}
          name="preview_field"
          label="Add a fact"
          fields={@available_fields}
        />
        <div :for={{key, value} <- @facts} class="flex flex-wrap items-end gap-2">
          <div class="min-w-0 flex-1">
            <ConditionEditor.value_input
              id={"#{@id}-preview-#{key}"}
              name={"facts[#{key}]"}
              label={@fields[key].label}
              field={@fields[key]}
              value={value}
            />
          </div>
          <Button.button
            variant={:tertiary}
            phx-click="remove_preview_fact"
            phx-target={@myself}
            phx-value-key={key}
            aria-label={"Remove #{@fields[key].label} from preview"}
          >
            Remove
          </Button.button>
        </div>
        <Button.button type="submit" variant={:secondary}>Run preview</Button.button>
      </form>
      <div :if={@preview} id={"#{@id}-preview-result"} aria-live="polite">
        <p>Result: {preview_summary(@preview.decision, @agents)}</p>
        <ol>
          <li :for={check <- @preview.checked}>
            {check.source |> to_string() |> String.replace("_", " ")} · {preview_outcome(
              check.outcome
            )}
          </li>
        </ol>
      </div>
    </div>
    """
  end

  defp rule_form(assigns) do
    existing_mode = assigns.edit.condition.mode

    modes = [
      {"Condition builder", "builder"},
      {"Existing workflow", "workflow"},
      {"Always", "always"}
    ]

    modes =
      if existing_mode in [:legacy, :restricted, :unavailable],
        do: [{summary(assigns.edit), to_string(existing_mode)} | modes],
        else: modes

    choices =
      selected_workflow(assigns.edit) ++ Enum.map(assigns.workflows.entries, &{&1.name, &1.id})

    destinations = [{"None", "none"} | Enum.map(assigns.agents, &{&1.name, to_string(&1.id)})]

    destinations =
      case assigns.edit do
        %{routing_mode: :agent, configured_agent_id: id} ->
          Enum.uniq_by(destinations ++ [{"Unavailable agent", to_string(id)}], &elem(&1, 1))

        _ ->
          destinations
      end

    assigns =
      assign(assigns,
        modes: modes,
        choices: Enum.uniq_by(choices, &elem(&1, 1)),
        destinations: destinations
      )

    ~H"""
    <form
      id={"#{@id}-rule-form"}
      phx-change="change_rule"
      phx-submit="apply_rule"
      phx-target={@myself}
      class="space-y-3"
    >
      <Select.select
        id={"#{@id}-mode"}
        name="mode"
        label="Condition"
        options={@modes}
        value={to_string(@edit.condition.mode)}
      />
      <Select.select
        id={"#{@id}-destination"}
        name="destination"
        label="Destination"
        options={@destinations}
        value={to_string(@edit.configured_agent_id || "none")}
      />
      <SearchableSelect.searchable_select
        :if={@edit.condition.mode == :workflow}
        id={"#{@id}-workflow"}
        name="workflow"
        label="Workflow"
        label_position="block"
        options={@choices}
        value={Map.get(@edit.condition, :id)}
      />
      <p :if={@edit.condition.mode in [:builder, :workflow]} class="zaq-field-helper">
        {if @edit.condition.mode == :builder,
          do: "Routing manages this condition workflow. Edit it here.",
          else: "This workflow stays locked while routing rules reference it."}
      </p>
      <Button.button
        :if={@edit.condition.mode == :workflow and @workflows.next_offset}
        variant={:secondary}
        phx-click="more_workflows"
        phx-target={@myself}
      >
        More workflows
      </Button.button>
      <ConditionEditor.editor
        :if={@edit.condition.mode == :builder}
        id={"#{@id}-conditions"}
        group={@edit.condition.params}
        fields={@fields}
        target={@myself}
        show_errors={not is_nil(@error)}
      />
      <div class="flex gap-2">
        <Button.button variant={:secondary} phx-click="cancel_edit" phx-target={@myself}>Back</Button.button>
        <Button.button type="submit">Apply to draft</Button.button>
      </div>
    </form>
    """
  end

  @impl true
  def handle_event("open_rules", _, %{assigns: %{count: count}} = socket)
      when is_integer(count) do
    socket =
      assign(socket,
        open?: true,
        editing: nil,
        error: nil,
        saved?: false,
        revision: nil,
        preview: nil,
        preview_open?: false,
        preview_facts: %{},
        preview_chat: "true"
      )

    {:noreply, load_scope(socket)}
  end

  def handle_event("close_rules", _, socket), do: {:noreply, assign(socket, open?: false)}

  def handle_event(_, _, %{assigns: %{open?: false}} = socket), do: {:noreply, socket}
  def handle_event(_, _, %{assigns: %{revision: nil}} = socket), do: {:noreply, socket}

  def handle_event(event, _, %{assigns: %{editing: nil}} = socket)
      when event in ~w(change_rule apply_rule condition_add condition_group condition_remove more_workflows),
      do: {:noreply, socket}

  def handle_event("cancel_edit", _, socket),
    do: {:noreply, assign(socket, editing: nil, error: nil)}

  def handle_event("new_rule", _, socket),
    do: {:noreply, assign(socket, editing: :new, edit: new_rule(), error: nil)}

  def handle_event("edit_rule", %{"id" => index}, socket) do
    {:noreply,
     with_rule(socket, index, fn rule, index ->
       assign(socket, editing: index, edit: rule, error: nil)
     end)}
  end

  def handle_event("remove_rule", %{"id" => index}, socket) do
    {:noreply,
     with_rule(socket, index, fn _, index ->
       assign_draft(socket, List.delete_at(socket.assigns.draft, index))
     end)}
  end

  def handle_event("duplicate_rule", %{"id" => index}, socket) do
    {:noreply,
     with_rule(socket, index, fn rule, index ->
       if rule.condition.mode in [:builder, :workflow] and
            length(socket.assigns.draft) < socket.assigns.rule_limit,
          do:
            assign_draft(
              socket,
              List.insert_at(socket.assigns.draft, index + 1, %{rule | id: nil})
            ),
          else: socket
     end)}
  end

  def handle_event("move_up", %{"id" => index}, socket) do
    {:noreply,
     with_rule(socket, index, fn rule, index ->
       if index > 0 and conditional?(rule) do
         draft = socket.assigns.draft |> List.delete_at(index) |> List.insert_at(index - 1, rule)
         assign_draft(socket, draft)
       else
         socket
       end
     end)}
  end

  def handle_event("change_rule", %{"_target" => target} = params, socket) do
    {:noreply, change_rule(socket, target, params)}
  end

  def handle_event("apply_rule", _params, socket) do
    edit = socket.assigns.edit

    draft =
      case socket.assigns.editing do
        :new -> socket.assigns.draft ++ [edit]
        index -> List.replace_at(socket.assigns.draft, index, edit)
      end

    cond do
      not valid_draft_rule?(edit) ->
        {:noreply, assign(socket, error: "Select a workflow or complete each condition group.")}

      Enum.count(draft, &(not conditional?(&1))) > 1 ->
        {:noreply, assign(socket, error: error_message(:invalid_routing_order))}

      length(draft) > socket.assigns.rule_limit ->
        {:noreply,
         assign(socket, error: "This scope already has #{socket.assigns.rule_limit} rules.")}

      true ->
        draft = Enum.sort_by(draft, &(not conditional?(&1)))
        {:noreply, socket |> assign_draft(draft) |> assign(editing: nil)}
    end
  end

  def handle_event(event, %{"path" => path}, socket)
      when event in ["condition_add", "condition_group", "condition_remove"] do
    operation =
      %{"condition_add" => :add, "condition_group" => :group, "condition_remove" => :remove}[
        event
      ]

    {:noreply,
     update_tree(socket, &ConditionEditor.change(&1, operation, path, socket.assigns.fields))}
  end

  def handle_event("more_workflows", _, socket) do
    {:noreply, more_workflows(socket)}
  end

  def handle_event("save_rules", _, socket) do
    request = %{
      operation: :replace_scope,
      scope: socket.assigns.scope,
      revision: socket.assigns.revision,
      rules: rule_commands(socket)
    }

    case dispatch(socket.assigns.current_user, :upsert_incoming_message_routing_rules, request) do
      {:ok, %{count: count}} ->
        {:noreply, socket |> assign(count: count, saved?: true) |> load_scope()}

      {:error, reason} ->
        {:noreply, assign(socket, error: error_message(reason))}

      _ ->
        {:noreply, assign(socket, error: error_message(:invalid_response))}
    end
  end

  def handle_event("toggle_preview", _, socket) do
    {:noreply, assign(socket, preview_open?: not socket.assigns.preview_open?)}
  end

  def handle_event("change_preview", params, %{assigns: %{preview_open?: true}} = socket) do
    socket = sync_preview(socket, params)

    case params do
      %{"_target" => ["preview_field"], "preview_field" => key} ->
        {:noreply, add_preview_fact(socket, key)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_preview_fact", %{"key" => key}, socket) do
    {:noreply,
     assign(socket, preview_facts: Map.delete(socket.assigns.preview_facts, key), preview: nil)}
  end

  def handle_event("preview_rules", params, %{assigns: %{preview_open?: true}} = socket) do
    socket = sync_preview(socket, params)

    request = %{
      scope: socket.assigns.scope,
      revision: socket.assigns.revision,
      rules: rule_commands(socket),
      facts: socket.assigns.preview_facts,
      chat: socket.assigns.preview_chat == "true"
    }

    case dispatch(socket.assigns.current_user, :preview_incoming_message_routing, request) do
      {:ok, preview} ->
        {:noreply, assign(socket, preview: preview, error: nil)}

      {:error, :stale_routing_rules} ->
        {:noreply, assign(socket, error: error_message(:stale_routing_rules))}

      {:error, _} ->
        {:noreply, assign(socket, error: "Could not run the routing preview.")}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp sync_preview(socket, params) do
    chat =
      case params["chat"] do
        value when value in ["true", "false"] -> value
        _ -> socket.assigns.preview_chat
      end

    submitted = if is_map(params["facts"]), do: params["facts"], else: %{}

    facts =
      Map.new(socket.assigns.preview_facts, fn {key, previous} ->
        {key, preview_value(Map.get(submitted, key), socket.assigns.fields[key], previous)}
      end)

    assign(socket, preview_chat: chat, preview_facts: facts, preview: nil)
  end

  defp preview_value(raw, field, _previous) when is_binary(raw) and byte_size(raw) <= 16_384,
    do: ConditionEditor.parse_value(raw, field.type)

  defp preview_value(_raw, _field, previous), do: previous

  defp add_preview_fact(socket, key) do
    case Map.fetch(socket.assigns.fields, key) do
      {:ok, field} ->
        facts =
          Map.put_new(socket.assigns.preview_facts, key, ConditionEditor.default_value(field))

        assign(socket, preview_facts: facts)

      :error ->
        socket
    end
  end

  defp load_scope(socket) do
    case dispatch(socket.assigns.current_user, :get_incoming_message_routing_rules, %{
           operation: :scope,
           scope: socket.assigns.scope
         }) do
      {:ok, data} ->
        assign(socket,
          count: data.count,
          rule_limit: data.rule_limit,
          draft: data.rules,
          original_conditions: Map.new(data.rules, &{&1.id, &1.condition}),
          agents: data.agents,
          workflows: data.workflows,
          fields: label_fields(data.fact_catalog),
          revision: data.revision,
          editing: nil,
          preview: nil,
          error: nil
        )

      _ ->
        assign(socket, error: "Could not load routing rules for this scope.")
    end
  end

  defp more_workflows(socket) do
    request = %{
      operation: :scope,
      scope: socket.assigns.scope,
      workflow_offset: socket.assigns.workflows.next_offset
    }

    case dispatch(socket.assigns.current_user, :get_incoming_message_routing_rules, request) do
      {:ok, %{workflows: page}} ->
        entries = Enum.uniq_by(socket.assigns.workflows.entries ++ page.entries, & &1.id)
        assign(socket, workflows: %{page | entries: entries})

      _ ->
        assign(socket, error: "Could not load more workflows.")
    end
  end

  defp dispatch(user, action, request) do
    EngineDispatch.dispatch(action, request,
      actor: BOActor.build(user),
      opts: [confidential: true]
    )
  end

  defp change_rule(socket, ["mode"], %{"mode" => mode}) do
    edit = socket.assigns.edit

    updated =
      case mode do
        "always" -> %{mode: :always}
        "builder" -> %{mode: :builder, params: %{"match" => "all", "conditions" => []}}
        "workflow" -> %{mode: :workflow}
        _ -> edit.condition
      end

    assign(socket, edit: %{edit | condition: updated})
  end

  defp change_rule(socket, ["destination"], %{"destination" => "none"}) do
    edit = socket.assigns.edit
    assign(socket, edit: %{edit | routing_mode: :none, configured_agent_id: nil}, error: nil)
  end

  defp change_rule(socket, ["destination"], %{"destination" => destination}) do
    edit = socket.assigns.edit

    case Enum.find(socket.assigns.agents, &(to_string(&1.id) == destination)) do
      %{id: id} ->
        assign(socket, edit: %{edit | routing_mode: :agent, configured_agent_id: id}, error: nil)

      nil ->
        assign(socket, error: "This agent is unavailable for routing.")
    end
  end

  defp change_rule(socket, ["workflow"], %{"workflow" => id}) do
    edit = socket.assigns.edit
    entry = Enum.find(socket.assigns.workflows.entries, &(&1.id == id))

    if entry,
      do: assign(socket, edit: %{edit | condition: Map.put(entry, :mode, :workflow)}),
      else: socket
  end

  defp change_rule(socket, ["condition", path, key], %{"condition" => condition})
       when is_map(condition) do
    case Map.get(condition, path) do
      %{^key => value} when is_binary(value) ->
        update_tree(
          socket,
          &ConditionEditor.update_control(&1, path, key, value, socket.assigns.fields)
        )

      _ ->
        socket
    end
  end

  defp change_rule(socket, _, _), do: socket

  defp update_tree(socket, update) do
    case socket.assigns.edit do
      %{condition: %{mode: :builder, params: params} = condition} = edit ->
        assign(socket, edit: %{edit | condition: %{condition | params: update.(params)}})

      _ ->
        socket
    end
  end

  defp assign_draft(socket, draft),
    do: assign(socket, draft: draft, error: nil, preview: nil, saved?: false)

  defp with_rule(socket, value, callback) when is_binary(value) do
    with {index, ""} when index >= 0 <- Integer.parse(value),
         rule when not is_nil(rule) <- Enum.at(socket.assigns.draft, index) do
      callback.(rule, index)
    else
      _ -> socket
    end
  end

  defp with_rule(socket, _value, _callback), do: socket

  defp new_rule,
    do: %{
      id: nil,
      routing_mode: :none,
      configured_agent_id: nil,
      condition: %{mode: :builder, params: %{"match" => "all", "conditions" => []}}
    }

  defp conditional?(%{condition: %{mode: mode}}), do: mode not in [:always, :legacy]

  defp valid_draft_rule?(%{condition: %{mode: :workflow} = condition}),
    do: is_binary(condition[:id])

  defp valid_draft_rule?(%{condition: %{mode: :builder, params: params}}),
    do: ConditionEditor.complete?(params)

  defp valid_draft_rule?(_), do: true

  defp rule_commands(socket) do
    Enum.map(socket.assigns.draft, fn rule ->
      condition =
        if socket.assigns.original_conditions[rule.id] == rule.condition do
          "keep"
        else
          condition_command(rule.condition)
        end

      rule
      |> Map.take([:id, :routing_mode, :configured_agent_id])
      |> Map.put(:condition, condition)
    end)
  end

  defp condition_command(%{mode: :always}), do: "always"
  defp condition_command(%{mode: :builder, params: params}), do: %{mode: :builder, params: params}
  defp condition_command(%{mode: :workflow, id: id}), do: %{mode: :workflow, workflow_id: id}
  defp condition_command(_), do: "keep"

  defp selected_workflow(%{condition: %{mode: :workflow, id: id, name: name}}), do: [{name, id}]
  defp selected_workflow(_), do: []
  defp summary(%{condition: %{mode: :workflow, name: name}}), do: name
  defp summary(%{condition: %{mode: :legacy}}), do: "Default eligibility"
  defp summary(%{condition: %{mode: :always}}), do: "Always"
  defp summary(%{condition: %{mode: :restricted}}), do: "Restricted workflow"
  defp summary(%{condition: %{mode: :unavailable}}), do: "Unavailable workflow"

  defp summary(%{
         condition: %{mode: :builder, params: %{"conditions" => [first | rest]} = params}
       }) do
    summarize_condition(params, first, rest)
  end

  defp summary(_), do: "Built condition"

  defp summarize_condition(_group, %{"key" => key}, []) do
    "Condition · #{fact_label(String.replace_prefix(key, "start.", ""))}"
  end

  defp summarize_condition(%{"match" => "any"}, _first, rest),
    do: "Any of #{length(rest) + 1} items"

  defp summarize_condition(_group, _first, rest), do: "All of #{length(rest) + 1} items"

  defp destination(%{routing_mode: :none}, _), do: "None"

  defp destination(rule, agents) do
    case Enum.find(agents, &(&1.id == rule.configured_agent_id)) do
      %{name: name} -> name
      nil -> "Unavailable agent"
    end
  end

  defp preview_summary(%{mode: :agent} = rule, agents),
    do: destination(Map.put(rule, :routing_mode, :agent), agents)

  defp preview_summary(%{mode: :none}, _), do: "Workflow-only (None)"
  defp preview_summary(%{mode: :silent}, _), do: "Silent capture"
  defp preview_summary(%{mode: :error, reason: :timeout}, _), do: "Condition evaluation timed out"
  defp preview_summary(_, _), do: "Condition could not be evaluated"
  defp preview_outcome(:matched), do: "Matched"
  defp preview_outcome(:non_match), do: "Did not match"
  defp preview_outcome(:destination_unavailable), do: "Destination unavailable"
  defp preview_outcome(_), do: "Evaluation failed"

  defp label_fields(facts) do
    Map.new(facts, fn {key, fact} -> {key, Map.put(fact, :label, fact_label(key))} end)
  end

  defp fact_label("is_dm"), do: "Direct message"
  defp fact_label("is_thread_reply"), do: "Thread reply"
  defp fact_label("has_text"), do: "Has text"
  defp fact_label("attachment_mime_types"), do: "Attachment MIME types"
  defp fact_label(key), do: key |> String.replace("_", " ") |> String.capitalize()

  defp error_message(:stale_routing_rules),
    do: "These rules changed since you opened them. Close and reopen to reload."

  defp error_message(:invalid_routing_order),
    do: "Keep one unconditional or default rule at the end of the list."

  defp error_message(:unauthorized), do: "You do not have permission to change these rules."

  defp error_message(_),
    do: "Could not save these rules. Check conditions, workflow access, and destinations."
end
