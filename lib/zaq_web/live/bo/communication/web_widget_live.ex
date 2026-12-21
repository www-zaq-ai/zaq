defmodule ZaqWeb.Live.BO.Communication.WebWidgetLive do
  @moduledoc "BO management of web widgets through confidential Engine domain events."

  use ZaqWeb, :live_view
  on_mount {ZaqWeb.Live.BO.Communication.ServiceGate, [:channels]}

  alias Zaq.Channels.AgentRouting
  alias Zaq.Channels.ProviderCatalog, as: ChannelProvider
  alias Zaq.ConnectorConfig.{FileSettings, WidgetSettings}
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias ZaqWeb.Components.{ConnectionSettings, FileDeliverySettings, LiveUpdateSettings}
  alias ZaqWeb.Helpers.DateFormat
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.Communication.AgentRoutingOptions
  alias ZaqWeb.Live.BO.Communication.CapabilitySnapshot
  alias ZaqWeb.Live.BO.Communication.IngressStatusUI

  @health_refresh_ms 15_000
  @policy_fields ~w(identity_issuer identity_audience same_site)

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:current_path, "/bo/channels/retrieval/web_widget")
      |> assign(:page_title, ChannelProvider.label("web_widget"))
      |> assign(:capabilities_snapshot, %{})
      |> assign(:capabilities_scope, nil)
      |> assign(:capabilities_error, true)
      |> assign(:capability_modal_open, false)
      |> assign(:configs, [])
      |> assign(:selected, nil)
      |> assign(:modal_open, false)
      |> assign(:installation_config, nil)
      |> assign(:base_url, nil)
      |> assign(:adapter, {:error, :channels_unavailable})
      |> assign(:snippet, {:error, :selection_required})
      |> assign(:authentication_key, nil)
      |> assign(:errors, %{})
      |> assign(:file_errors, %{})
      |> assign(:file_draft, nil)
      |> assign(:settings_tab, :main)
      |> assign(:recovery_message, nil)
      |> assign(:ingress_statuses, %{})
      |> assign(:changed_settings, MapSet.new())
      |> assign(:health_timer, nil)
      |> assign(:form, to_form(default_params(), as: :widget))
      |> assign(:agent_options, agent_options(socket))

    {:ok, reload(socket, nil)}
  end

  @impl true
  def handle_info(:refresh_widget_statuses, socket) do
    {:noreply, refresh_health(socket)}
  end

  @impl true
  def handle_async(:widget_statuses, {:ok, result}, socket) do
    {:noreply,
     socket
     |> assign(:configs, result.configs)
     |> assign(:ingress_statuses, result.statuses)
     |> assign(:base_url, result.base_url)
     |> assign(:adapter, result.adapter)
     |> schedule_health_refresh()}
  end

  def handle_async(:widget_statuses, _failure, socket) do
    statuses = Map.new(socket.assigns.configs, &{&1.id, unknown_health()})
    {:noreply, socket |> assign(:ingress_statuses, statuses) |> schedule_health_refresh()}
  end

  @impl true
  def handle_event("open_capabilities", _params, socket) do
    config_id =
      case {socket.assigns[:modal_open], socket.assigns[:selected]} do
        {true, %{id: id}} -> id
        _ -> nil
      end

    request = CapabilitySnapshot.request("web_widget", config_id)

    socket =
      if socket.assigns[:capabilities_error] != false or
           socket.assigns[:capabilities_scope] != request or
           not is_map(socket.assigns[:capabilities_snapshot]) do
        capabilities = dispatch(socket, :channels, :channel_capability_snapshot, request)
        assign_capabilities(socket, capabilities, request)
      else
        socket
      end

    {:noreply, assign(socket, :capability_modal_open, true)}
  end

  def handle_event("close_capabilities", _params, socket),
    do: {:noreply, assign(socket, :capability_modal_open, false)}

  def handle_event("switch_settings_tab", params, socket),
    do: ConnectionSettings.switch_settings_tab(params, socket)

  def handle_event("new_connector", _params, socket),
    do: {:noreply, socket |> reload(:new) |> assign(:modal_open, true)}

  def handle_event("select_connector", %{"id" => id}, socket),
    do: {:noreply, socket |> reload(id) |> assign(:modal_open, true)}

  def handle_event("close_modal", _params, socket) do
    {:noreply,
     socket
     |> clear_key()
     |> assign(
       modal_open: false,
       capability_modal_open: false,
       capabilities_snapshot: %{},
       capabilities_scope: nil,
       capabilities_error: true,
       file_draft: nil
     )}
  end

  def handle_event("open_installation", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.configs, &(to_string(&1.id) == id)) do
      nil -> {:noreply, failure(socket, :connector_not_found)}
      config -> {:noreply, open_installation(socket, config)}
    end
  end

  def handle_event("close_installation", _params, socket),
    do: {:noreply, close_installation(socket)}

  def handle_event("reload_configuration", _params, socket),
    do: {:noreply, socket |> clear_flash() |> reload(selected_id(socket))}

  def handle_event("validate", %{"widget" => params} = event, socket) do
    socket = update_live_update_draft(socket, event)
    {socket, _retained_params} = capture_file_draft(socket, params)
    params = widget_draft_params(socket.assigns.form, params)

    changed =
      case Map.get(event, "_target") do
        ["widget", field] when field in @policy_fields ->
          MapSet.put(socket.assigns.changed_settings, field)

        _ ->
          socket.assigns.changed_settings
      end

    target = event |> Map.get("_target", []) |> List.last()
    socket = assign(socket, :changed_settings, changed)

    {:noreply,
     socket
     |> assign(:file_errors, file_draft_errors(params, socket))
     |> assign(:errors, update_validation_errors(socket.assigns.errors, target, params, socket))
     |> assign(:form, to_form(params, as: :widget))}
  end

  def handle_event("save", %{"widget" => params} = event, socket) do
    socket = update_live_update_draft(socket, event)
    {socket, retained_params} = capture_file_draft(socket, params)
    draft = widget_draft_params(socket.assigns.form, params)
    socket = assign(socket, :form, to_form(draft, as: :widget))

    case widget_routing_params(retained_params, socket) do
      {:ok, params} ->
        params = preserve_legacy_settings(params, socket)

        params =
          if socket.assigns.selected,
            do: Map.put(params, "live_updates", socket.assigns.live_update_policy),
            else: params

        params =
          if Map.has_key?(params, "allowed_domains"),
            do: Map.update!(params, "allowed_domains", &split_origins/1),
            else: params

        request = %{
          op: :save,
          id: selected_id(socket),
          revision: revision(socket),
          params: params
        }

        {:noreply, save_configuration(socket, request, "Configuration saved.")}

      {:error, reason} ->
        {:noreply, failure(socket, reason)}
    end
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.configs, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, failure(socket, :connector_not_found)}

      config ->
        request = %{
          op: :save,
          id: config.id,
          revision: config.revision,
          params: %{"enabled" => !config.enabled}
        }

        socket =
          socket
          |> clear_key()
          |> assign(:selected, config)
          |> assign(:form, to_form(form_params(config), as: :widget))

        message = if config.enabled, do: "Configuration disabled.", else: "Configuration enabled."
        {:noreply, save_configuration(socket, request, message)}
    end
  end

  def handle_event(event, _params, socket) when event in ["generate_key", "rotate_key"] do
    op = if event == "generate_key", do: :generate_key, else: :rotate_key
    request = %{op: op, id: selected_id(socket), revision: revision(socket)}

    case settings(socket, request) do
      {:ok, result} ->
        {:noreply,
         socket
         |> saved(result, "Key generated. Copy it now and securely provision your host backend.")
         |> assign(:authentication_key, result.authentication_key)}

      {:error, reason} ->
        {:noreply, failure(socket, reason)}
    end
  end

  def handle_event("dismiss_key", _params, socket), do: {:noreply, clear_key(socket)}

  def handle_event("archive", %{"id" => id}, socket) do
    config = Enum.find(socket.assigns.configs, &(to_string(&1.id) == id))

    case archive_configuration(socket, config) do
      {:ok, result} ->
        socket = socket |> reload(nil) |> assign(:modal_open, false)

        message =
          if match?({:pending, _}, result.runtime),
            do: "Configuration archived; runtime cleanup is pending.",
            else: "Configuration archived."

        {:noreply, put_flash(socket, :info, message)}

      {:error, reason} ->
        {:noreply, failure(socket, reason)}
    end
  end

  def handle_event("archive", _params, socket),
    do: {:noreply, failure(socket, :connector_not_found)}

  defp archive_configuration(_socket, nil), do: {:error, :connector_not_found}

  defp archive_configuration(socket, config) do
    dispatch(socket, :engine, :archive_channel_connector, %{
      channel_config_id: config.id,
      provider: "web_widget",
      kind: "retrieval",
      revision: config.revision
    })
  end

  defp reload(socket, id) do
    case settings(socket, %{op: :snapshot, id: id}) do
      {:ok, snapshot} -> apply_snapshot(socket, snapshot)
      {:error, reason} -> failure(socket, reason)
    end
  end

  defp saved(socket, result, message) do
    socket = apply_snapshot(socket, result.snapshot)

    if result.runtime == :synced,
      do: put_flash(socket, :info, message),
      else:
        socket
        |> assign(
          :recovery_message,
          "Configuration saved, but runtime synchronization failed. Reload the configuration, then save again to retry."
        )
        |> put_flash(:error, message <> " Runtime synchronization failed.")
  end

  defp save_configuration(socket, request, message) do
    case settings(socket, request) do
      {:ok, result} ->
        saved(socket, result, message)

      {:error, {:validation, errors}} ->
        show_validation_errors(socket, errors, request.id)

      {:error, reason} ->
        failure(socket, reason)
    end
  end

  defp show_validation_errors(
         %{assigns: %{modal_open: false, selected: config}} = socket,
         errors,
         _id
       ) do
    {file_errors, field_errors} = Map.pop(errors, :file_delivery, %{})
    fields = Map.delete(field_errors, :capabilities)

    messages =
      for value <- Map.values(file_errors) ++ Map.values(fields),
          message <- List.wrap(value),
          is_binary(message),
          String.trim(message) != "",
          do: message

    guidance =
      if file_errors == %{},
        do: "Open Edit to review the configuration.",
        else: "Open Edit and review Advanced → File delivery."

    name = if config, do: config.name, else: "widget configuration"

    put_flash(
      socket,
      :error,
      Enum.join(["Could not update #{name}." | messages] ++ [guidance], " ")
    )
  end

  defp show_validation_errors(socket, errors, id) do
    socket = recover_capabilities(socket, errors, id)
    file_errors = Map.get(errors, :file_delivery, %{})

    errors =
      errors
      |> Map.drop([:file_delivery, :capabilities])
      |> Map.drop(Map.keys(socket.assigns.live_update_errors))

    advanced? =
      file_settings_visible?(
        socket.assigns.capabilities_snapshot,
        socket.assigns.selected,
        socket.assigns.capabilities_error
      )

    policy_errors? = socket.assigns.live_update_errors != %{}

    socket
    |> clear_key()
    |> assign(:errors, errors)
    |> assign(:file_errors, file_errors)
    |> assign(
      :settings_tab,
      ConnectionSettings.tab_for_errors(socket.assigns.settings_tab, %{
        main: errors != %{} || (!advanced? && policy_errors?),
        advanced: file_errors != %{} || (advanced? && policy_errors?)
      })
    )
  end

  defp file_settings_visible?(snapshot, selected, capabilities_error) do
    stored_settings = if selected, do: selected.file_delivery, else: %{}
    FileSettings.visible?(snapshot, stored_settings) || capabilities_error
  end

  defp assign_capabilities(socket, capabilities, scope) do
    socket
    |> CapabilitySnapshot.apply_result(capabilities)
    |> assign(:capabilities_scope, scope)
  end

  defp recover_capabilities(socket, errors, id) do
    case FileSettings.validation_capabilities(errors) do
      nil ->
        socket

      capabilities ->
        assign_capabilities(socket, capabilities, CapabilitySnapshot.request("web_widget", id))
    end
  end

  defp apply_snapshot(socket, snapshot) do
    socket
    |> clear_key()
    |> assign_capabilities(snapshot.capabilities, snapshot.capabilities_scope)
    |> assign(:configs, snapshot.configs)
    |> assign(:selected, snapshot.selected)
    |> assign(:live_update_policy, snapshot.selected && snapshot.selected.live_updates)
    |> assign(:live_update_errors, %{})
    |> assign(:base_url, snapshot.base_url)
    |> assign(:adapter, snapshot.adapter)
    |> assign(:errors, %{})
    |> assign(:file_errors, %{})
    |> assign(:file_draft, nil)
    |> assign(:settings_tab, :main)
    |> assign(:recovery_message, nil)
    |> assign(:form, to_form(form_params(snapshot.selected), as: :widget))
    |> assign(:installation_config, nil)
    |> assign(:snippet, {:error, :selection_required})
    |> assign(:changed_settings, MapSet.new())
    |> assign(:ingress_statuses, %{})
    |> refresh_health(snapshot)
  end

  defp update_live_update_draft(socket, event) do
    if socket.assigns.selected do
      policy =
        LiveUpdateSettings.merge_params(
          socket.assigns.live_update_policy,
          Map.get(event, "live_updates", %{})
        )

      assign(socket,
        live_update_policy: policy,
        live_update_errors: LiveUpdateSettings.errors(policy)
      )
    else
      socket
    end
  end

  defp preserve_legacy_settings(params, %{assigns: %{selected: nil}}), do: params

  defp preserve_legacy_settings(params, socket) do
    Enum.reduce(@policy_fields, params, fn field, acc ->
      original = Map.get(socket.assigns.selected, policy_key(field))

      if is_nil(original) and Map.get(acc, field) == "" and
           not MapSet.member?(socket.assigns.changed_settings, field),
         do: Map.delete(acc, field),
         else: acc
    end)
  end

  defp refresh_health(socket, snapshot \\ nil) do
    socket = cancel_health_timer(socket)

    if connected?(socket) do
      user = socket.assigns.current_user

      start_async(socket, :widget_statuses, fn ->
        snapshot = snapshot || fetch_settings_snapshot(user)

        enabled = Enum.filter(snapshot.configs, & &1.enabled)

        statuses =
          enabled
          |> IngressStatusUI.collect(&fetch_widget_health(user, &1))
          |> Map.new(&{&1.id, &1.status})

        %{
          configs: snapshot.configs,
          statuses: statuses,
          base_url: snapshot.base_url,
          adapter: snapshot.adapter
        }
      end)
    else
      socket
    end
  end

  defp fetch_settings_snapshot(user) do
    {:ok, snapshot} =
      dispatch_user(user, :engine, :widget_connector_settings, %{op: :snapshot, id: :new})

    snapshot
  end

  defp fetch_widget_health(user, config) do
    request = %{provider: "web_widget", channel_config_id: config.id}

    user
    |> dispatch_user(:channels, :channel_ingress_status, request)
    |> IngressStatusUI.normalize_response()
  end

  defp schedule_health_refresh(socket) do
    socket = cancel_health_timer(socket)
    timer = Process.send_after(self(), :refresh_widget_statuses, @health_refresh_ms)
    assign(socket, :health_timer, timer)
  end

  defp cancel_health_timer(socket) do
    if socket.assigns.health_timer, do: Process.cancel_timer(socket.assigns.health_timer)
    assign(socket, :health_timer, nil)
  end

  defp open_installation(socket, config) do
    socket
    |> clear_key()
    |> assign(:installation_config, config)
    |> assign(:snippet, settings(socket, %{op: :embed_script, id: config.id}))
  end

  defp close_installation(socket) do
    socket
    |> assign(:installation_config, nil)
    |> assign(:snippet, {:error, :selection_required})
  end

  defp format_key_rotation(value), do: DateFormat.format_datetime_long(value)

  defp selected_id(%{assigns: %{selected: nil}}), do: :new
  defp selected_id(socket), do: socket.assigns.selected.id
  defp revision(%{assigns: %{selected: nil}}), do: nil
  defp revision(socket), do: socket.assigns.selected.revision

  defp clear_key(socket), do: assign(socket, :authentication_key, nil)

  defp default_params do
    Map.merge(WidgetSettings.defaults(), %{
      "name" => "",
      "allowed_domains" => "",
      "rules" => routing_form(nil, ""),
      "enabled" => false
    })
  end

  defp form_params(nil), do: default_params()

  defp form_params(selected) do
    %{
      "name" => selected.name,
      "allowed_domains" => Enum.join(selected.allowed_domains, "\n"),
      "rules" => routing_form(selected, selected.agent_id),
      "enabled" => selected.enabled,
      "identity_issuer" => selected.identity_issuer || "",
      "identity_audience" => selected.identity_audience || "",
      "same_site" => selected.same_site || "",
      "file_delivery" => FileSettings.form_values(selected.file_delivery)
    }
  end

  defp widget_draft_params(form, params) do
    draft = FileDeliverySettings.draft_params(params, ["file_delivery"], {:partial, form})
    Map.merge(form.params, draft)
  end

  defp capture_file_draft(socket, params) do
    params = FileDeliverySettings.form_params(params, ["file_delivery"])

    case Map.fetch(params, "file_delivery") do
      {:ok, submitted} ->
        {assign(socket, :file_draft, submitted), params}

      :error when socket.assigns.capabilities_error and is_map(socket.assigns.file_draft) ->
        {socket, Map.put(params, "file_delivery", socket.assigns.file_draft)}

      :error ->
        {socket, params}
    end
  end

  defp split_origins(value) when is_binary(value),
    do:
      value
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

  defp split_origins(value), do: value

  defp form_validation_errors(params, socket) do
    params = preserve_legacy_settings(params, socket)

    params
    |> Map.take(["allowed_domains", "identity_issuer", "identity_audience", "same_site"])
    |> Map.update("allowed_domains", [], &split_origins/1)
    |> WidgetSettings.validation_errors()
  end

  defp file_draft_errors(params, socket) do
    if FileSettings.visible?(socket.assigns.capabilities_snapshot) or
         Map.has_key?(params, "file_delivery") do
      with {:ok, settings} <- FileSettings.normalize_form(Map.get(params, "file_delivery", %{})),
           :ok <- FileSettings.validate(settings, socket.assigns.capabilities_snapshot) do
        %{}
      else
        {:error, errors} -> errors
      end
    else
      %{}
    end
  end

  defp update_validation_errors(errors, field, params, socket) when is_binary(field) do
    errors = Map.reject(errors, fn {key, _messages} -> to_string(key) == field end)

    case field_errors(form_validation_errors(params, socket), field) do
      [] -> errors
      messages -> Map.put(errors, field, messages)
    end
  end

  defp update_validation_errors(errors, _field, _params, _socket), do: errors

  defp field_errors(errors, field) do
    Enum.find_value(errors, [], fn {key, messages} ->
      if to_string(key) == to_string(field), do: messages
    end)
  end

  defp unscoped_error_messages(errors) do
    rendered_fields =
      ~w(name allowed_domains agent_id identity_issuer identity_audience same_site enabled)

    errors
    |> Enum.reject(fn {field, _messages} -> to_string(field) in rendered_fields end)
    |> Enum.flat_map(fn {_field, messages} -> List.wrap(messages) end)
  end

  defp routing_scope(nil), do: %{}
  defp routing_scope(selected), do: %{channel_config_id: selected.id}

  defp routing_form(selected, choice) do
    scope = routing_scope(selected)
    fields = Map.new(scope, fn {key, value} -> {to_string(key), to_string(value)} end)
    %{AgentRoutingOptions.rule_key(scope) => Map.put(fields, "choice", choice)}
  end

  defp routing_value(form, selected),
    do:
      get_in(form.params, [
        "rules",
        AgentRoutingOptions.rule_key(routing_scope(selected)),
        "choice"
      ]) || ""

  # The shared form describes canonical scopes; this screen manages exactly one
  # connector. Do not let browser fields choose a Person, topic or another widget.
  defp widget_routing_params(%{"rules" => _, "agent_id" => _}, _socket),
    do: {:error, :invalid_request}

  defp widget_routing_params(%{"rules" => fields} = params, socket) do
    with {:ok, [rule]} <- AgentRoutingOptions.form_rules(fields),
         true <-
           Map.drop(rule, [:routing_mode, :configured_agent_id]) ==
             routing_scope(socket.assigns.selected) do
      {:ok, params |> Map.delete("rules") |> Map.put("agent_id", routing_choice(rule))}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp widget_routing_params(params, _socket), do: {:ok, params}

  defp routing_choice(%{routing_mode: :clear}), do: AgentRouting.select_value(nil)
  defp routing_choice(%{routing_mode: :none}), do: AgentRouting.select_value(:none)
  defp routing_choice(%{configured_agent_id: id}), do: AgentRouting.select_value(id)

  defp agent_options(socket) do
    agents =
      case dispatch(socket, :agent, :system_config_agent_list_active_agents, %{}) do
        agents when is_list(agents) ->
          Enum.filter(agents, &Map.get(&1, :conversation_enabled, false))

        _ ->
          []
      end

    agents
    |> AgentRoutingOptions.agent_options()
    |> List.keyreplace(
      AgentRouting.none_value(),
      1,
      {"NONE — do not route to an agent", AgentRouting.none_value()}
    )
  end

  defp settings(socket, request),
    do: dispatch(socket, :engine, :widget_connector_settings, request)

  defp dispatch(socket, role, action, request) do
    dispatch_user(socket.assigns.current_user, role, action, request)
  end

  defp dispatch_user(user, role, action, request) do
    event =
      Event.new(request, role,
        actor: BOActor.build(user),
        opts: [action: action, confidential: true]
      )

    case NodeRouter.dispatch(event) do
      %Event{response: response} -> response
      _ -> {:error, :service_unavailable}
    end
  rescue
    _error -> {:error, :service_unavailable}
  catch
    _kind, _reason -> {:error, :service_unavailable}
  end

  defp failure(socket, :stale_connector) do
    socket
    |> clear_key()
    |> assign(
      :recovery_message,
      "Configuration changed elsewhere. Reload it before making and saving your changes again."
    )
  end

  defp failure(socket, reason),
    do: socket |> clear_key() |> put_flash(:error, error_message(reason))

  defp error_message(:missing_global_base_url),
    do: "Configure the global base URL in System Configuration first."

  defp error_message(:widget_runtime_not_configured),
    do: "Install and configure the widget adapter before enabling."

  defp error_message(:invalid_request), do: "Invalid configuration request."
  defp error_message(:invalid_agent), do: "Choose a conversation-enabled agent."
  defp error_message(:connector_not_found), do: "Configuration not found or archived."

  defp error_message(:key_already_exists),
    do: "A key already exists. Use Rotate authentication key."

  defp error_message(_reason),
    do: "The operation is unavailable. Reopen the configuration and try again."

  defp adapter_available?({:ok, %{available?: true}}), do: true
  defp adapter_available?(_adapter), do: false

  defp policy_key("identity_issuer"), do: :identity_issuer
  defp policy_key("identity_audience"), do: :identity_audience
  defp policy_key("same_site"), do: :same_site

  defp widget_health(config, statuses) do
    if config.enabled,
      do: Map.get(statuses, config.id, %{status: :pending, summary: "Checking widget readiness"}),
      else: %{status: :disabled, summary: "Disabled"}
  end

  defp unknown_health, do: %{status: :unknown, summary: "Widget readiness cannot be verified"}

  defp policy_hint(selected, statuses, key) do
    effective =
      if selected,
        do: get_in(statuses, [selected.id, :effective_settings, key]),
        else: nil

    case effective do
      %{value: value, source: source} when is_binary(value) ->
        "Effective: #{value} (#{source}). Saved changes require adapter support and synchronization."

      _ ->
        "Effective value is unverified. Blank legacy fields preserve existing adapter configuration."
    end
  end

  attr :message, :string, required: true

  defp configuration_recovery(assigns) do
    ~H"""
    <div class="space-y-3">
      <ZaqWeb.Components.DesignSystem.FeedbackBanner.feedback_banner
        id="widget-recovery-error"
        kind={:error}
        message={@message}
        auto_dismiss={false}
        dismissible={false}
      />
      <ZaqWeb.Components.DesignSystem.Button.button
        id="reload-widget-config"
        variant={:secondary}
        phx-click="reload_configuration"
      >Reload configuration</ZaqWeb.Components.DesignSystem.Button.button>
    </div>
    """
  end

  defp snippet_message({:error, :missing_global_base_url}),
    do: "Configure the global base URL to generate the installation script."

  defp snippet_message({:error, :selection_required}),
    do: "Save the configuration to generate its installation script."

  defp snippet_message(_result), do: "The adapter's installation script is unavailable."
end
