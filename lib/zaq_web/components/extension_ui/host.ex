defmodule ZaqWeb.Components.ExtensionUI.Host do
  @moduledoc """
  Mounts one named extension target in a Back Office page or slot. The host
  owns the view revision, local overlays and gesture state; the Engine owns
  authorization, the negotiated catalog and all Gateway exchanges.

  A fixed placement can pass a `receipt_scope` to keep its authorized receipts
  when the catalog temporarily has no target to render. Remove the actor when
  authorization is lost; receipts are never shared between operators.
  """

  use ZaqWeb, :live_component

  import ZaqWeb.Components.DesignSystem.FeedbackBanner, only: [feedback_banner: 1]

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiTarget
  alias ZaqWeb.Components.{BOModal, Drawer}
  alias ZaqWeb.Components.DesignSystem.{Button, OutcomeList}
  alias ZaqWeb.Components.ExtensionUI.{Client, PageRoute, Renderer, Submission, Uploads}
  alias ZaqWeb.Live.BO.AI.BOActor

  @doc "Forwards provider catalog changes to this LiveView's extension hosts."
  def watch_action_catalog(socket, component_ids) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Zaq.PubSub, Extension.ui_bindings_topic())

      attach_hook(
        socket,
        :extension_ui_action_catalog,
        :handle_info,
        &forward_action_catalog(&1, &2, component_ids)
      )
    else
      socket
    end
  end

  defp forward_action_catalog({:extension_ui_bindings_changed, server}, socket, component_ids) do
    for id <- component_ids do
      send_update(__MODULE__, id: id, action_catalog_changed: server)
    end

    {:halt, socket}
  end

  defp forward_action_catalog(_message, socket, _component_ids), do: {:cont, socket}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       ui_session: Ecto.UUID.generate(),
       server: nil,
       timezone: nil,
       actor: nil,
       mount_request: nil,
       receipt_scope: nil,
       mount_ref: nil,
       page_request: nil,
       embedded?: false,
       stale_read_parameters: nil,
       stale_read_message: nil,
       reload_label: nil,
       receipt_destination: nil,
       receipt_status_labels: %{},
       busy_messages: %{},
       notify_busy?: false,
       externally_blocked?: false,
       card_id: nil,
       card_link: nil,
       card_status: [],
       empty_card: [],
       navigation: :inline,
       notify_mutation?: false,
       main: nil,
       drawer: nil,
       binding_recovery: nil,
       confirmation: nil,
       pending: nil,
       feedback: nil,
       receipt: nil,
       retired_uploads: []
     )}
  end

  @impl true
  def update(%{prune_uploads: true}, socket), do: {:ok, prune_uploads(socket)}

  def update(%{catalog_changed: server}, socket) do
    if (is_nil(server) or socket.assigns.server in [nil, server]) && socket.assigns.actor do
      runtime = get_in(socket.assigns.binding_recovery, [:runtime])
      {:ok, reload(socket, socket.assigns.page_request, runtime)}
    else
      {:ok, socket}
    end
  end

  def update(%{action_catalog_changed: server}, socket) do
    next =
      cond do
        is_nil(socket.assigns.actor) ->
          socket

        action_bound?(socket.assigns.main, server) ->
          reload(socket, socket.assigns.page_request, server)

        match?(%{runtime: ^server}, socket.assigns.binding_recovery) ->
          if socket.assigns.pending do
            assign(socket, :binding_recovery, %{runtime: server, retry?: true})
          else
            reload(socket, socket.assigns.page_request, server)
          end

        action_bound?(socket.assigns.drawer, server) ->
          close_drawer(socket)

        true ->
          socket
      end

    {:ok, next}
  end

  def update(%{request: request, current_user: user} = assigns, socket) do
    socket = assign(socket, id: assigns.id, notify_busy?: Map.get(assigns, :notify_busy?, false))
    actor = Client.actor(user, socket.assigns.ui_session)
    server = Map.get(assigns, :server)
    navigation = Map.get(assigns, :navigation, :inline)
    receipt_scope = Map.get(assigns, :receipt_scope, request)
    same_operator? = {actor, server} == {socket.assigns.actor, socket.assigns.server}
    same_receipt_scope? = same_operator? and receipt_scope == socket.assigns.receipt_scope

    changed? = request != socket.assigns.mount_request or not same_receipt_scope?
    retain_receipt? = same_receipt_scope? or (navigation == :page_route and same_operator?)

    socket =
      if changed? do
        socket
        |> clear_views()
        |> assign(
          mount_request: request,
          mount_ref: if(same_receipt_scope?, do: socket.assigns.mount_ref, else: make_ref()),
          actor: actor,
          server: server,
          receipt_scope: receipt_scope,
          receipt: retained_receipt(socket.assigns.receipt, same_receipt_scope?, retain_receipt?),
          page_request: request
        )
        |> load(request, :main)
      else
        socket
      end

    {:ok,
     assign(socket,
       host_links?: BOActor.super_admin?(user),
       timezone: Map.get(assigns, :timezone),
       navigation: navigation,
       embedded?: Map.get(assigns, :embedded?, false),
       stale_read_parameters: Map.get(assigns, :stale_read_parameters),
       stale_read_message: Map.get(assigns, :stale_read_message),
       reload_label: Map.get(assigns, :reload_label),
       receipt_destination: Map.get(assigns, :receipt_destination),
       receipt_status_labels: Map.get(assigns, :receipt_status_labels, %{}),
       busy_messages: Map.get(assigns, :busy_messages, %{}),
       externally_blocked?: Map.get(assigns, :externally_blocked?, false),
       card_id: Map.get(assigns, :card_id),
       card_link: Map.get(assigns, :card_link),
       card_status: Map.get(assigns, :card_status, []),
       empty_card: Map.get(assigns, :empty_card, []),
       notify_mutation?: Map.get(assigns, :notify_mutation?, false)
     )}
  end

  defp action_bound?(%{runtime: runtime, view: %{action_bindings: bindings}}, runtime),
    do: not is_nil(bindings)

  defp action_bound?(_entry, _runtime), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} tabindex="-1" aria-busy={@pending != nil}>
      {if !@main, do: render_slot(@empty_card, if(@pending, do: :checking, else: :unavailable))}
      <div
        :if={@main || (@empty_card == [] && (@pending || @feedback || @receipt))}
        class={if(@embedded?, do: "space-y-4", else: "zaq-layout-stack-tight")}
      >
        <p :if={!@embedded?} class="zaq-text-caption">{gettext("Provided by ZAQ Gateway")}</p>
        <p :if={@pending && (!@main || @busy_messages != %{})} role="status" class="zaq-text-body-sm">
          {busy_message(@pending, @main, @busy_messages)}
        </p>
        <.host_feedback
          :if={!@drawer}
          id={@id}
          feedback={@feedback}
          receipt={@receipt}
          embedded={@embedded?}
          destination={@receipt_destination}
          status_labels={@receipt_status_labels}
        />
        <Button.button
          :if={@reload_label && @mount_request && @feedback && !@main && !@pending}
          variant={:tertiary}
          disabled={@externally_blocked?}
          phx-click="extension-reload"
          phx-target={@myself}
        >
          {@reload_label}
        </Button.button>
        <Renderer.graph
          :if={@main}
          id={surface_id(@id, :main)}
          view={@main.view}
          token={@main.token}
          target={@myself}
          blocked={@externally_blocked? || @pending != nil || @drawer != nil || @confirmation != nil}
          spent={@main.spent}
          secret_revision={@main.secret_revision}
          field_errors={@main.field_errors}
          ordinary_edits={@main.ordinary_edits}
          provider_tables={@main.provider_tables}
          uploads={assigns[:uploads] || %{}}
          timezone={@timezone}
          host_links?={@host_links?}
          card_id={@card_id}
          card_link={@card_link}
        >
          <:card_status>{render_slot(@card_status)}</:card_status>
        </Renderer.graph>
        <span
          :if={@main && @main.focus_after_install}
          id={"#{@id}-focus-#{@main.token}"}
          hidden
          phx-mounted={JS.focus(to: "##{@main.focus_after_install}")}
        />
      </div>
      <Drawer.drawer
        :if={@drawer}
        id={"#{@id}-drawer"}
        is_open
        on_close={drawer_close(@drawer, @confirmation, @myself)}
        return_focus_id={@drawer.return_focus}
      >
        <:header>
          <h2 id={"#{@id}-drawer-title"} class="zaq-text-h2">{gettext("Gateway details")}</h2>
        </:header>
        <.host_feedback
          id={"#{@id}-drawer"}
          feedback={@feedback}
          receipt={@receipt}
          embedded={false}
          destination={nil}
          status_labels={%{}}
        />
        <Renderer.graph
          id={surface_id(@id, :drawer)}
          view={@drawer.view}
          token={@drawer.token}
          target={@myself}
          blocked={@externally_blocked? || @pending != nil || @confirmation != nil}
          spent={@drawer.spent}
          secret_revision={@drawer.secret_revision}
          field_errors={@drawer.field_errors}
          ordinary_edits={@drawer.ordinary_edits}
          provider_tables={@drawer.provider_tables}
          uploads={assigns[:uploads] || %{}}
          timezone={@timezone}
          host_links?={@host_links?}
        />
      </Drawer.drawer>
      <.confirmation_dialog
        :if={@confirmation}
        id={@id}
        confirmation={@confirmation}
        target={@myself}
      />
    </div>
    """
  end

  defp drawer_close(_drawer, %{token: token}, target),
    do: JS.push("extension-cancel", target: target, value: %{confirmation: token})

  defp drawer_close(drawer, nil, target),
    do: JS.push("extension-close", target: target, value: %{view: drawer.token})

  defp busy_message(%{operation: :interact, mutation?: true}, _main, messages),
    do: Map.get(messages, :mutation, gettext("Applying changes…"))

  defp busy_message(
         %{operation: :interact, mutation?: false, node_id: id},
         %{view: view},
         messages
       ) do
    activity =
      if match?(%{profile: %{kind: :row_button}}, view.graph.nodes[id]),
        do: :selection,
        else: :read

    Map.get(messages, activity, gettext("Loading extension…"))
  end

  defp busy_message(_pending, _main, messages),
    do: Map.get(messages, :render, gettext("Loading extension…"))

  defp host_feedback(assigns) do
    ~H"""
    <.feedback_banner
      :if={@feedback}
      id={"#{@id}-feedback"}
      kind={elem(@feedback, 0)}
      message={elem(@feedback, 1)}
      auto_dismiss={false}
      dismissible={false}
    />
    <div :if={@receipt} class={if(@embedded && @receipt.labels != %{}, do: "sr-only")}>
      <.feedback_banner
        id={"#{@id}-receipt"}
        kind={@receipt.kind}
        message={@receipt.message}
        auto_dismiss={false}
        dismissible={false}
      />
    </div>
    <ol
      :if={@receipt && @receipt.items != [] && @receipt.labels == %{}}
      aria-label={gettext("Change results")}
      class="zaq-layout-stack-tight"
    >
      <li :for={item <- @receipt.items} class="zaq-text-body-sm">
        {gettext("Item %{number}: %{status}",
          number: item.ordinal,
          status: item_status(item.item_status)
        )}
      </li>
    </ol>
    <%= if @receipt && @receipt.labels != %{} do %>
      <%= if @destination do %>
        <.portal id={"#{@id}-outcomes-portal"} target={"##{@destination}"}>
          <OutcomeList.outcome_list
            id={"#{@id}-outcomes"}
            outcomes={labelled_outcomes(@receipt, @status_labels)}
          />
        </.portal>
      <% else %>
        <OutcomeList.outcome_list
          id={"#{@id}-outcomes"}
          outcomes={labelled_outcomes(@receipt, @status_labels)}
        />
      <% end %>
    <% end %>
    """
  end

  defp confirmation_dialog(assigns) do
    confirmation = assigns.confirmation
    value = %{confirmation: confirmation.token}
    cancel = JS.push("extension-cancel", target: assigns.target, value: value)
    accept = JS.push("extension-confirm", target: assigns.target, value: value)

    return_focus =
      if confirmation.surface == :drawer,
        do: "##{assigns.id}-drawer [data-drawer-panel]",
        else: "##{assigns.id}"

    assigns = assign(assigns, cancel: cancel, accept: accept, return_focus: return_focus)

    ~H"""
    <BOModal.modal_shell
      id={"#{@id}-confirmation"}
      cancel_event={@cancel}
      role="alertdialog"
      aria-modal="true"
      aria-labelledby={"#{@id}-confirmation-prompt"}
      phx-mounted={JS.focus(to: "##{@id}-confirmation-cancel")}
      phx-remove={JS.focus(to: @return_focus)}
    >
      <.focus_wrap id={"#{@id}-confirmation-focus"}>
        <div class="zaq-modal-body">
          <p id={"#{@id}-confirmation-prompt"} class="zaq-text-body">{@confirmation.prompt}</p>
        </div>
        <div class="zaq-modal-confirm-actions">
          <Button.button id={"#{@id}-confirmation-cancel"} variant={:secondary} phx-click={@cancel}>
            {gettext("Cancel")}
          </Button.button>
          <Button.button variant={:primary} danger={@confirmation.destructive?} phx-click={@accept}>
            {@confirmation.label}
          </Button.button>
        </div>
      </.focus_wrap>
    </BOModal.modal_shell>
    """
  end

  @impl true
  def handle_event(
        "extension-reload",
        _params,
        %{
          assigns: %{
            reload_label: label,
            externally_blocked?: false,
            mount_request: request,
            pending: nil,
            main: nil,
            feedback: {_, _}
          }
        } = socket
      )
      when is_binary(label) and is_map(request),
      do: {:noreply, reload(socket, request)}

  def handle_event("extension-control", params, socket) do
    with {:ok, surface, entry, id} <- gesture(socket, params),
         {:ok, %{control: %{submit: :NO_SUBMISSION} = control}} <- control(entry, id) do
      {:noreply,
       interact(socket, surface, entry, id, {:node, id}, nil, control.action == :MUTATE)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("extension-link", params, socket) do
    with {:ok, _surface, entry, id} <- gesture(socket, params),
         %{node: %{target: target}, profile: %{kind: :link}} <-
           Map.get(entry.view.graph.nodes, id) do
      {:noreply, navigate(socket, target)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("extension-submit", %{"control" => submitter} = params, socket) do
    with {:ok, surface, entry, form_id} <- gesture(socket, params),
         {:ok, id} <- parse_node_id(submitter),
         false <- MapSet.member?(entry.spent, id),
         {:ok, %{form_id: ^form_id, control: %{submit: mode}}} <- control(entry, id) do
      socket =
        update(socket, surface, fn entry ->
          %{entry | secret_revision: entry.secret_revision + 1, field_errors: %{}}
        end)

      case submission(socket, entry, form_id, mode, params) do
        {:ok, submission} ->
          socket = remember_edits(socket, surface, entry, form_id, submission)
          {:noreply, interact(socket, surface, entry, id, {:node, id}, submission, true)}

        :error ->
          {:noreply, put_error(socket, :invalid_argument)}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("extension-upload-remove", %{"ref" => ref} = params, socket) do
    with {:ok, _surface, entry, id} <- gesture(socket, params),
         {name, _binding} <- Map.get(entry.uploads, id),
         {complete, pending} <- uploaded_entries(socket, name),
         true <- Enum.any?(complete ++ pending, &(&1.ref == ref and not &1.cancelled?)) do
      {:noreply, Uploads.cancel(socket, name, ref)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(
        "extension-close",
        %{"view" => token},
        %{assigns: %{drawer: %{token: token}}} = socket
      ) do
    {:noreply, close_drawer(socket)}
  end

  def handle_event("extension-cancel", %{"confirmation" => token}, socket) do
    case socket.assigns.confirmation do
      %{token: ^token, instance: instance, handle: handle} ->
        request = %{operation: :cancel_confirmation, instance: instance, token: handle}
        {:noreply, socket |> assign(:confirmation, nil) |> cleanup(request)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("extension-confirm", %{"confirmation" => token}, socket) do
    with %{token: ^token, view: view, surface: surface, handle: handle} <-
           socket.assigns.confirmation,
         nil <- socket.assigns.pending,
         %{token: ^view} = entry <- socket.assigns[surface] do
      socket = assign(socket, :confirmation, nil)
      {:noreply, interact(socket, surface, entry, nil, {:confirm, handle}, nil, true)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("extension-table", params, socket) do
    with {:ok, surface, entry, id} <- gesture(socket, params),
         {:ok, table} <- Map.fetch(entry.provider_tables, id),
         {:ok, page} <- table_page(params["page"], table) do
      {:noreply, load_provider_tables(socket, surface, [id], page)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp table_page("first", _table), do: {:ok, :first}
  defp table_page("next", %{has_next?: true}), do: {:ok, :next}
  defp table_page(_page, _table), do: :error

  @impl true
  def handle_async({:extension_cleanup, _ref}, _result, socket), do: {:noreply, socket}

  def handle_async({:extension_ui, ref}, result, socket) do
    case socket.assigns.pending do
      %{ref: ^ref} = pending ->
        {:noreply, apply_current_result(set_pending(socket, nil), pending, result)}

      _ ->
        {:noreply, discard_result(socket, result)}
    end
  end

  defp apply_current_result(
         %{assigns: %{binding_recovery: recovery}} = socket,
         %{operation: :render, surface: :main} = pending,
         result
       )
       when not is_nil(recovery) do
    case result do
      {:ok, {_, _, _, {:error, reason}}} when reason in [:unauthorized, :ERROR_CODE_DENIED] ->
        apply_result(socket, pending, result)

      _ when recovery.retry? ->
        socket
        |> discard_result(result)
        |> reload(socket.assigns.page_request, recovery.runtime)

      _ ->
        socket = apply_result(socket, pending, result)
        assign(socket, :binding_recovery, if(is_nil(socket.assigns.main), do: recovery))
    end
  end

  defp apply_current_result(socket, pending, result), do: apply_result(socket, pending, result)

  defp submission(_socket, entry, form_id, :FORM_VALUES, params) do
    fields = Map.get(params, Submission.field_namespace(entry.view, form_id), %{})
    protected = Map.get(params, "protected_secret", %{})

    case Submission.values(entry.view, form_id, fields, protected) do
      {:ok, values} -> {:ok, {:values, values}}
      :error -> :error
    end
  end

  defp submission(socket, entry, form_id, :FORM_FILE, params) do
    with false <- Map.has_key?(params, "fields") or Map.has_key?(params, "protected_secret"),
         {:ok, payload} <- Uploads.consume(socket, entry, form_id) do
      {:ok, {:file_payload, payload}}
    else
      _ -> :error
    end
  end

  defp submission(_socket, _entry, _form_id, _mode, _params), do: :error

  defp remember_edits(socket, surface, entry, form_id, {:values, %{fields: fields}}) do
    by_binding = Map.new(fields, &{&1.id, &1.value})

    edits =
      for %{node: node} <- Map.values(Submission.inputs(entry.view, form_id)),
          %{protected?: false} <- [entry.view.forms[form_id].bindings[node.binding.id]],
          into: %{} do
        {node.node_id, Map.get(by_binding, node.binding.id)}
      end

    update(socket, surface, &%{&1 | ordinary_edits: Map.merge(&1.ordinary_edits, edits)})
  end

  defp remember_edits(socket, _surface, _entry, _form_id, _submission), do: socket

  defp reload(socket, request, recover_runtime \\ nil) do
    socket
    |> clear_views()
    |> assign(page_request: request, binding_recovery: recovery_for(recover_runtime))
    |> load(request, :main)
  end

  defp recovery_for(nil), do: nil
  defp recovery_for(runtime), do: %{runtime: runtime, retry?: false}

  defp navigate(%{assigns: %{navigation: :page_route}} = socket, target) do
    case PageRoute.path(target) do
      {:ok, path} -> push_patch(socket, to: path)
      :error -> put_error(socket, :invalid_argument)
    end
  end

  defp navigate(socket, target), do: reload(socket, %{surface: :page, target: target})

  defp clear_views(socket) do
    socket
    |> release_view(socket.assigns.main)
    |> release_view(socket.assigns.drawer)
    |> set_pending(nil)
    |> assign(main: nil, drawer: nil, binding_recovery: nil, confirmation: nil, feedback: nil)
  end

  defp close_drawer(socket) do
    pending = socket.assigns.pending
    pending = if match?(%{surface: :drawer}, pending), do: nil, else: pending

    socket
    |> release_view(socket.assigns.drawer)
    |> set_pending(pending)
    |> assign(drawer: nil, confirmation: nil)
  end

  defp load(socket, request, surface, origin \\ nil) do
    if connected?(socket) && socket.assigns.actor && is_map(request) do
      dispatch(socket, Map.put(request, :operation, :render), %{
        operation: :render,
        surface: surface,
        origin: origin
      })
    else
      socket
    end
  end

  defp interact(socket, surface, entry, id, gesture, submission, mutation?) do
    request = %{
      operation: :interact,
      instance: entry.instance,
      gesture: gesture,
      submission: submission
    }

    pending = %{
      operation: :interact,
      surface: surface,
      origin: id && Renderer.node_id(surface_id(socket.assigns.id, surface), id),
      node_id: id,
      mutation?: mutation?
    }

    socket =
      if get_in(entry.view.action_bindings, [:triggers, id]) == true,
        do: spend_control(socket, pending),
        else: socket

    dispatch(socket, request, pending)
  end

  defp load_provider_tables(socket, surface, ids, page \\ :first)
  defp load_provider_tables(socket, _surface, [], _page), do: socket

  defp load_provider_tables(socket, surface, [table | remaining], page) do
    entry = socket.assigns[surface]
    request = %{operation: :table, instance: entry.instance, table: table, page: page}
    pending = %{operation: :table, surface: surface, table: table, remaining: remaining}

    socket
    |> update(
      surface,
      &put_in(&1.provider_tables[table], %{status: :loading, rows: [], has_next?: false})
    )
    |> dispatch(request, pending)
  end

  defp dispatch(socket, request, pending) do
    ref = make_ref()
    actor = socket.assigns.actor
    server = socket.assigns.server
    mount_ref = socket.assigns.mount_ref
    view_pid = self()

    socket
    |> set_pending(Map.put(pending, :ref, ref))
    |> assign(:feedback, nil)
    |> start_async({:extension_ui, ref}, fn ->
      {actor, server, mount_ref, Client.request(request, actor, server, view_pid)}
    end)
  end

  defp set_pending(socket, pending) do
    busy? = not is_nil(pending)
    was_busy? = not is_nil(socket.assigns.pending)

    if socket.assigns.notify_busy? and busy? != was_busy? do
      send(self(), {:extension_ui_busy, socket.assigns.id, busy?})
    end

    assign(socket, :pending, pending)
  end

  defp cleanup(socket, request) do
    cleanup(socket, request, socket.assigns.actor, socket.assigns.server)
  end

  defp cleanup(socket, request, actor, server) do
    start_async(socket, {:extension_cleanup, make_ref()}, fn ->
      Client.request(request, actor, server)
    end)
  end

  defp apply_result(socket, %{operation: :table} = pending, result) do
    table =
      case result do
        {:ok,
         {_, _, _, {:ok, %{binding_effect: :table, table_id: id, rows: rows, has_next?: next?}}}}
        when id == pending.table ->
          %{status: :ready, rows: rows, has_next?: next?}

        _ ->
          %{status: :error, rows: [], has_next?: false}
      end

    socket
    |> update(pending.surface, &put_in(&1.provider_tables[pending.table], table))
    |> load_provider_tables(pending.surface, pending.remaining)
  end

  defp apply_result(socket, pending, {:ok, {_actor, _server, _mount_ref, {:ok, result}}}) do
    case pending.operation do
      :render -> install(socket, pending.surface, result, pending.origin)
      :interact -> apply_reply(socket, pending, result)
    end
  end

  defp apply_result(
         socket,
         %{surface: _, node_id: _} = pending,
         {:ok, {_, _, _, {:error, {:field_errors, messages}}}}
       ) do
    socket
    |> rearm_control(pending)
    |> assign(:receipt, nil)
    |> show_field_errors(pending, messages)
  end

  defp apply_result(
         socket,
         %{operation: :interact} = pending,
         {:ok, {_, _, _, {:error, {:invalid_submission, _reason}}}}
       ) do
    socket
    |> rearm_control(pending)
    |> put_error(:invalid_argument)
  end

  defp apply_result(
         socket,
         pending,
         {:ok, {_actor, _server, _mount_ref, {:error, :outcome_unknown}}}
       ),
       do: reconcile_unknown(socket, pending)

  defp apply_result(socket, _pending, {:ok, {_actor, _server, _mount_ref, {:error, reason}}}),
    do: put_error(socket, reason)

  defp apply_result(socket, %{mutation?: true} = pending, {:exit, _reason}),
    do: reconcile_unknown(socket, pending)

  defp apply_result(socket, _pending, _result), do: put_error(socket, :unavailable)

  defp reconcile_unknown(socket, pending) do
    socket
    |> spend_control(pending)
    |> record_receipt(%{status: :MUTATION_STATUS_OUTCOME_UNKNOWN, items: []})
  end

  defp install(socket, surface, %{view: view} = entry, origin) do
    socket = clear_uploads(socket, socket.assigns[surface])

    if Renderer.supported?(view) do
      token = Ecto.UUID.generate()

      {socket, uploads} =
        Uploads.install(socket, surface_id(socket.assigns.id, surface), token, view)

      entry =
        Map.merge(entry, %{
          token: token,
          return_focus: origin,
          spent: MapSet.new(),
          secret_revision: 0,
          field_errors: %{},
          ordinary_edits: %{},
          provider_tables: %{},
          focus_after_install: nil,
          uploads: uploads
        })

      if entry[:retain_tables?] do
        assign(socket, surface, %{
          entry
          | provider_tables: socket.assigns[surface].provider_tables
        })
      else
        table_ids = get_in(view.action_bindings, [:tables]) || []
        tables = Map.new(table_ids, &{&1, %{status: :loading, rows: [], has_next?: false}})

        socket
        |> assign(surface, %{entry | provider_tables: tables})
        |> load_provider_tables(surface, Enum.sort(table_ids))
      end
    else
      socket
      |> release_view(entry)
      |> assign(surface, nil)
      |> put_error(:ERROR_CODE_UNSUPPORTED)
    end
  end

  defp apply_reply(socket, pending, %{binding_effect: :applied, refresh: refresh}) do
    socket
    |> record_receipt(%{status: :MUTATION_STATUS_APPLIED, items: []})
    |> load_provider_tables(pending.surface, refresh)
  end

  defp apply_reply(socket, pending, %{binding_effect: :read, refresh: refresh}),
    do: load_provider_tables(socket, pending.surface, refresh)

  defp apply_reply(
         socket,
         %{surface: surface, node_id: id} = pending,
         %{
           receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED},
           effect: {:replacement, entry}
         } = reply
       ) do
    old = socket.assigns[surface]
    socket = socket |> record_reply_receipt(reply) |> install(surface, entry, old.return_focus)

    if socket.assigns[surface] do
      socket = put_notice(socket, reply.notice)

      case control(old, id) do
        {:ok, %{form_id: form_id}} when is_integer(form_id) ->
          edits = Submission.recovery_edits(old, entry.view, form_id)

          socket
          |> update(surface, &%{&1 | ordinary_edits: edits})
          |> put_field_errors(pending, reply.fields)

        _ ->
          socket
      end
    else
      socket
    end
  end

  defp apply_reply(socket, pending, reply) do
    socket
    |> record_reply_receipt(reply)
    |> maybe_spend_control(pending, reply.receipt)
    |> put_field_errors(pending, reply.fields)
    |> apply_effect(pending, reply.effect)
    |> put_notice(reply.notice)
  end

  defp apply_effect(socket, %{surface: surface} = pending, {:replacement, entry}) do
    old = socket.assigns[surface]
    focus = replacement_focus(socket.assigns.id, pending, old, entry)
    socket = install(socket, surface, entry, old.return_focus)

    if focus && socket.assigns[surface],
      do: update(socket, surface, &%{&1 | focus_after_install: focus}),
      else: socket
  end

  defp apply_effect(socket, %{surface: surface, origin: origin}, {:drawer_open, grant}) do
    return_focus = if surface == :drawer, do: socket.assigns.drawer.return_focus, else: origin
    socket |> close_drawer() |> load(Map.put(grant, :surface, :drawer), :drawer, return_focus)
  end

  defp apply_effect(socket, _pending, {:close_drawer, true}), do: close_drawer(socket)

  defp apply_effect(socket, _pending, {:navigate, target}), do: navigate(socket, target)

  defp apply_effect(socket, %{surface: surface}, {:confirmation, confirmation}) do
    entry = socket.assigns[surface]

    assign(socket, :confirmation, %{
      surface: surface,
      instance: entry.instance,
      view: entry.token,
      token: Ecto.UUID.generate(),
      handle: confirmation.accept_handle,
      prompt: confirmation.prompt,
      label: confirmation.accept_label || gettext("Confirm"),
      destructive?: confirmation.accept_destructive == true
    })
  end

  defp apply_effect(
         socket,
         %{surface: :main, mutation?: false},
         {:error_code, :ERROR_CODE_STALE}
       ),
       do: recover_stale_read(socket)

  defp apply_effect(socket, _pending, {:error_code, reason}), do: put_error(socket, reason)
  defp apply_effect(socket, _pending, {:error, reason}), do: put_error(socket, reason)

  defp apply_effect(socket, _pending, _effect), do: socket

  defp replacement_focus(id, %{surface: :main, mutation?: false, node_id: origin}, old, entry) do
    if match?(%{profile: %{kind: :row_button}}, old.view.graph.nodes[origin]) do
      Enum.find_value(entry.view.graph.nodes, id, fn
        {node_id, %{node: %{renderer_key: "zaq.button.read-selected"}}} ->
          Renderer.node_id(surface_id(id, :main), node_id)

        _node ->
          nil
      end)
    end
  end

  defp replacement_focus(_id, _pending, _old, _entry), do: nil

  defp recover_stale_read(socket) do
    case {socket.assigns.mount_request, socket.assigns.stale_read_parameters} do
      {%{surface: {:slot, _}, target: %UiTarget{} = target} = request, [_ | _] = parameters} ->
        message =
          socket.assigns.stale_read_message || gettext("This view changed. Showing a fresh view.")

        socket
        |> clear_views()
        |> load(%{request | target: %{target | parameters: parameters}}, :main)
        |> assign(:feedback, {:warning, message})

      _ordinary_mount ->
        put_error(socket, :ERROR_CODE_STALE)
    end
  end

  defp discard_result(socket, {:ok, {actor, server, mount_ref, {:ok, result}}}) do
    socket =
      case result do
        %{instance: instance} ->
          cleanup(socket, %{operation: :close, instance: instance}, actor, server)

        %{effect: {:replacement, %{instance: instance}}} ->
          cleanup(socket, %{operation: :close, instance: instance}, actor, server)

        _ ->
          socket
      end

    if mount_ref == socket.assigns.mount_ref do
      record_receipt(socket, Map.get(result, :receipt))
    else
      socket
    end
  end

  defp discard_result(socket, {:ok, {_actor, _server, mount_ref, {:error, :outcome_unknown}}}) do
    if mount_ref == socket.assigns.mount_ref do
      record_receipt(socket, %{status: :MUTATION_STATUS_OUTCOME_UNKNOWN, items: []})
    else
      socket
    end
  end

  defp discard_result(socket, _result), do: socket

  defp release_view(socket, nil), do: socket

  defp release_view(socket, entry) do
    socket
    |> clear_uploads(entry)
    |> cleanup(%{operation: :close, instance: entry.instance})
  end

  defp clear_uploads(socket, %{uploads: uploads}) when map_size(uploads) > 0 do
    {socket, retired} = Uploads.retire(socket, uploads)

    case socket.assigns.retired_uploads do
      [] -> socket |> assign(:retired_uploads, retired) |> prune_uploads()
      names -> assign(socket, :retired_uploads, retired ++ names)
    end
  end

  defp clear_uploads(socket, _entry), do: socket

  defp prune_uploads(socket) do
    {socket, waiting} = Uploads.prune(socket, socket.assigns.retired_uploads)

    if waiting != [] do
      send_update_after(__MODULE__, [id: socket.assigns.id, prune_uploads: true], 50)
    end

    assign(socket, :retired_uploads, waiting)
  end

  defp maybe_spend_control(socket, _pending, nil), do: socket
  defp maybe_spend_control(socket, pending, _receipt), do: spend_control(socket, pending)

  defp spend_control(socket, %{surface: surface, node_id: id}) when not is_nil(id) do
    update(socket, surface, fn entry -> %{entry | spent: MapSet.put(entry.spent, id)} end)
  end

  defp spend_control(socket, _pending), do: socket

  defp rearm_control(socket, %{surface: surface, node_id: id}) do
    update(socket, surface, &%{&1 | spent: MapSet.delete(&1.spent, id)})
  end

  defp gesture(
         %{assigns: %{pending: nil, confirmation: nil, externally_blocked?: false} = assigns},
         %{
           "view" => token,
           "node" => value
         }
       ) do
    surface = if assigns.drawer, do: :drawer, else: :main

    with %{token: ^token} = entry <- assigns[surface],
         {:ok, id} <- parse_node_id(value),
         false <- MapSet.member?(entry.spent, id) do
      {:ok, surface, entry, id}
    else
      _ -> :error
    end
  end

  defp gesture(_socket, _params), do: :error

  defp parse_node_id(id) when is_integer(id) and id in 1..4_294_967_295, do: {:ok, id}

  defp parse_node_id(id) when is_binary(id) and byte_size(id) in 1..10 do
    case Integer.parse(id) do
      {integer, ""} -> parse_node_id(integer)
      _ -> :error
    end
  end

  defp parse_node_id(_id), do: :error

  defp control(entry, id) do
    with %{node: %{control: %{control_handle: handle}}} <- Map.get(entry.view.graph.nodes, id) do
      Map.fetch(entry.view.controls, handle)
    end
  end

  defp put_field_errors(socket, _pending, []), do: socket

  defp put_field_errors(socket, pending, fields) do
    messages = Map.new(fields, &{&1.binding_id, &1.field_message})

    show_field_errors(socket, pending, messages)
  end

  defp show_field_errors(socket, %{surface: surface, node_id: id}, by_binding) do
    update(socket, surface, fn entry ->
      {:ok, %{form_id: form_id}} = control(entry, id)

      errors =
        for %{node: node} <- Map.values(Submission.inputs(entry.view, form_id)),
            message = Map.get(by_binding, node.binding.id),
            into: %{} do
          {node.node_id, [message]}
        end

      %{entry | field_errors: errors}
    end)
  end

  defp retained_receipt(nil, _same_scope?, _retain?), do: nil
  defp retained_receipt(receipt, true, true), do: receipt
  defp retained_receipt(receipt, false, true), do: %{receipt | labels: %{}}
  defp retained_receipt(_receipt, _same_scope?, false), do: nil

  defp record_reply_receipt(socket, %{
         receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED, items: []},
         fields: fields,
         notice: notice
       })
       when fields != [] or not is_nil(notice),
       do: assign(socket, :receipt, nil)

  defp record_reply_receipt(socket, %{receipt: receipt, effect: {:replacement, %{view: view}}}) do
    labels = if Renderer.supported?(view), do: view.result_labels, else: %{}
    record_receipt(socket, receipt, labels)
  end

  defp record_reply_receipt(socket, reply), do: record_receipt(socket, reply.receipt)

  defp record_receipt(socket, receipt, labels \\ %{})
  defp record_receipt(socket, nil, _labels), do: socket

  defp record_receipt(socket, %{status: status, items: items}, labels) do
    if status in [
         :MUTATION_STATUS_APPLIED,
         :MUTATION_STATUS_UNCHANGED,
         :MUTATION_STATUS_PARTIAL,
         :MUTATION_STATUS_OUTCOME_UNKNOWN
       ] do
      notify_mutation(socket)
    end

    {kind, message} =
      case status do
        :MUTATION_STATUS_APPLIED -> {:info, gettext("Changes applied.")}
        :MUTATION_STATUS_UNCHANGED -> {:info, gettext("No changes were applied.")}
        :MUTATION_STATUS_NOT_EXECUTED -> {:warning, gettext("The change was not submitted.")}
        :MUTATION_STATUS_PARTIAL -> {:warning, gettext("Only some changes were applied.")}
        :MUTATION_STATUS_OUTCOME_UNKNOWN -> {:warning, outcome_unknown()}
      end

    assign(socket, :receipt, %{
      kind: kind,
      message: message,
      items: Enum.sort_by(items, & &1.ordinal),
      labels: labels
    })
  end

  defp labelled_outcomes(receipt, status_labels) do
    for item <- receipt.items do
      %{
        identifier:
          Map.get(receipt.labels, item.ordinal, gettext("Item %{number}", number: item.ordinal)),
        status: Map.get(status_labels, item.item_status, item_status(item.item_status)),
        tone: item_tone(item.item_status)
      }
    end
  end

  defp item_tone(:ITEM_STATUS_APPLIED), do: :success
  defp item_tone(:ITEM_STATUS_STAGED), do: :accent
  defp item_tone(:ITEM_STATUS_UNCHANGED), do: :neutral
  defp item_tone(:ITEM_STATUS_INVALID), do: :danger
  defp item_tone(:ITEM_STATUS_CONFLICT), do: :danger
  defp item_tone(_status), do: :warning

  defp notify_mutation(socket) do
    if socket.assigns.notify_mutation?, do: send(self(), :extension_ui_refresh_after_mutation)
  end

  defp item_status(:ITEM_STATUS_APPLIED), do: gettext("Applied")
  defp item_status(:ITEM_STATUS_STAGED), do: gettext("Staged")
  defp item_status(:ITEM_STATUS_UNCHANGED), do: gettext("Unchanged")
  defp item_status(:ITEM_STATUS_INVALID), do: gettext("Invalid")
  defp item_status(:ITEM_STATUS_CONFLICT), do: gettext("Conflict")
  defp item_status(:ITEM_STATUS_BLOCKED), do: gettext("Blocked")
  defp item_status(:ITEM_STATUS_UNAVAILABLE), do: gettext("Unavailable")
  defp item_status(:ITEM_STATUS_OUTCOME_UNKNOWN), do: gettext("Outcome unknown")

  defp put_notice(socket, nil), do: socket

  defp put_notice(socket, %{text: text, tone: :ERROR}),
    do: assign(socket, :feedback, {:error, text})

  defp put_notice(socket, %{text: text, tone: :WARNING}),
    do: assign(socket, :feedback, {:warning, text})

  defp put_notice(socket, %{text: text}), do: assign(socket, :feedback, {:info, text})

  defp put_error(socket, reason) when reason in [:unauthorized, :ERROR_CODE_DENIED] do
    if socket.assigns.navigation == :page_route, do: send(self(), :extension_page_denied)
    socket |> clear_views() |> assign(:receipt, nil)
  end

  defp put_error(socket, reason) when reason in [:stale, :ERROR_CODE_STALE] do
    socket
    |> clear_views()
    |> assign(:feedback, {:warning, gettext("This view changed. Reopen it to continue.")})
  end

  defp put_error(socket, reason) do
    message =
      case reason do
        :ERROR_CODE_UNSUPPORTED ->
          gettext("This view needs an unsupported component.")

        :ERROR_CODE_BUSY ->
          gettext("Gateway is busy with another operation. Try again when it finishes.")

        :invalid_argument ->
          gettext("Some values could not be submitted.")

        :outcome_unknown ->
          outcome_unknown()

        :ERROR_CODE_OUTCOME_UNKNOWN ->
          outcome_unknown()

        _ ->
          gettext("Gateway content is temporarily unavailable.")
      end

    assign(socket, :feedback, {:warning, message})
  end

  defp outcome_unknown,
    do: gettext("Gateway could not confirm the outcome. Refresh the view before trying again.")

  defp surface_id(id, surface), do: "#{id}-#{surface}"
end
