defmodule ZaqWeb.Live.BO.System.SystemConfigLive do
  @moduledoc """
  Back-office system settings orchestration. Configuration persistence is owned
  by System through Engine events; embedded schemas provide local form feedback.
  """
  use ZaqWeb, :live_view

  require Logger

  alias ReqLLM.Provider.Adapter
  alias Zaq.Agent.MCP
  alias Zaq.Agent.ProviderModels
  alias Zaq.Agent.ProviderSpec
  alias Zaq.Agent.ZAQRouter
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Config
  alias Zaq.Engine.Events
  alias Zaq.Event
  alias Zaq.System.EmbeddingConfig
  alias Zaq.System.ImageToTextConfig
  alias Zaq.System.OperationModelConfig
  alias Zaq.System.OutboundHttpPolicy, as: SystemOutboundHttpPolicy
  alias Zaq.System.PeopleAccessConfig
  alias Zaq.System.RetrievalConfig
  alias Zaq.System.TelemetryConfig
  alias Zaq.System.WebBrowsingConfig
  alias Zaq.Utils.Map, as: MapUtils
  alias Zaq.Utils.ParseUtils
  alias ZaqWeb.Components.ExtensionUI.{Client, Host, Placements}
  alias ZaqWeb.Helpers.Timezone
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.Communication.OAuthPopupUI
  alias ZaqWeb.Live.BO.DataSourceBrowser
  alias ZaqWeb.Live.BO.DataSourceEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.AICredentialEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.ConnectCredentialEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.ConnectEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.ConnectHelpers
  alias ZaqWeb.Live.BO.System.SystemConfig.EmbeddingEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.GlobalEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.ImageToTextEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.MCPEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.MCPRows
  alias ZaqWeb.Live.BO.System.SystemConfig.RetrievalEvents
  alias ZaqWeb.Live.BO.System.SystemConfig.SkillsTab
  alias ZaqWeb.Live.BO.System.SystemConfig.TelemetryEvents
  alias ZaqWeb.Live.DeviceSignInPolling
  alias ZaqWeb.StudioRuntime

  @extension_host_id "system-configuration-extension"

  def mount(_params, session, socket) do
    node_router_module = node_router_module_from_session(session)
    Process.put({__MODULE__, :node_router_module}, node_router_module)

    if connected?(socket), do: Phoenix.PubSub.subscribe(Zaq.PubSub, "bo:studio_runtime")

    {:ok,
     socket
     |> Host.watch_action_catalog([@extension_host_id])
     |> put_private(:extension_catalog_listener, true)
     |> assign(:current_path, "/bo/system-config")
     |> assign(:page_title, "System Configuration")
     |> assign(:active_tab, :ai_credentials)
     |> assign(:extension_tab, nil)
     |> assign(:extension_user, nil)
     |> assign(:extension_host_id, @extension_host_id)
     |> assign(:requested_extension_tab, nil)
     |> assign(:extension_tabs, [])
     |> assign(:extension_ui_session, Ecto.UUID.generate())
     |> load_extension_tabs()
     |> assign(:studio_running, StudioRuntime.running?())
     |> assign(:studio_can_start, StudioRuntime.authorized?(socket.assigns.current_user))
     |> assign(:people_access_config, nil)
     |> assign(:people_access_form, nil)
     |> assign(:people_access_load_error, nil)
     |> assign(:node_router_module, node_router_module)
     |> assign(:ai_credential_modal, false)
     |> assign(:ai_device_attempt, nil)
     |> assign(:ai_device_policy, nil)
     |> assign(:ai_credential_delete_confirm_modal, false)
     |> assign(:ai_credential_action, :new)
     |> assign(:ai_credential_id, nil)
     |> assign(:oauth_claim_modal, false)
     |> assign(:oauth_claim_url, nil)
     |> assign(:embedding_unlock_modal, false)
     |> assign(:embedding_save_confirm_modal, false)
     |> assign(:pending_embedding_params, nil)
     |> assign(:mcp_endpoint_modal, false)
     |> assign(:mcp_endpoint_delete_confirm_modal, false)
     |> assign(:mcp_endpoint_action, :new)
     |> assign(:mcp_endpoint_id, nil)
     |> assign(:mcp_filter_name, "")
     |> assign(:mcp_filter_type, "all")
     |> assign(:mcp_filter_status, "all")
     |> assign(:mcp_page, 1)
     |> assign(:mcp_per_page, 20)
     |> assign(:http_credential_provider_modal, false)
     |> assign(:http_credential_provider_action, :new)
     |> assign(:http_credential_provider_id, nil)
     |> assign(:global_agent_options, global_agent_options())
     |> assign(:global_default_agent_id, engine_get_global_default_agent_id())
     |> assign(:global_base_url, engine_get_global_base_url() || "")
     |> assign(:global_language, engine_get_system_language())
     |> assign(:global_timezone, engine_get_system_timezone())
     |> assign(:skill_resource_config, engine_get_skill_resource_config())
     |> assign_skill_resource_picker()
     |> assign(:web_browsing_config, %WebBrowsingConfig{})
     |> assign(:web_browsing_load_error, nil)
     |> assign(:web_browsing_sources, [])
     |> assign(:web_browsing_source_id, nil)
     |> assign(:web_browsing_folder_modal, false)
     |> assign(:web_browsing_new_folder_modal, false)
     |> assign(:web_browsing_folder_entries, [])
     |> assign(:web_browsing_folder_stack, [])
     |> assign(:web_browsing_folder_error, nil)
     |> assign(:detected_timezone, nil)
     |> assign(:ai_provider_options, provider_options(fn _ -> true end))
     |> assign(:connect_grants_modal, false)
     |> assign(:connect_credential_modal, false)
     |> assign(:connect_credential_action, :edit)
     |> assign(:connect_credential_changeset, nil)
     |> assign(:connect_credential_form, nil)
     |> assign(:connect_credential_errors, [])
     |> assign(:connect_default_scopes_text, "")
     |> assign(:oauth_behaviours, engine_connect_oauth_behaviours())
     |> assign(:selected_connect_credential, nil)
     |> assign(:selected_connect_grants, [])
     |> assign(:ai_grants, [])
     |> assign(:selected_connect_refresh_schedule, %{})
     |> load_ai_credential_form()
     |> load_ai_credentials()
     |> load_ai_grants()
     |> load_connect_credentials()
     |> load_mcp_endpoint_form()
     |> load_mcp_endpoints()
     |> load_outbound_http_policy_form()
     |> load_http_credential_provider_form()
     |> load_http_credential_providers()
     |> load_telemetry_form()
     |> assign(:model_credential_options, credential_options())
     |> load_embedding_form()
     |> load_image_to_text_form()}
  end

  def handle_params(%{"tab" => "ext." <> _suffix = tab}, _uri, socket) do
    {:noreply, socket |> assign(:requested_extension_tab, tab) |> select_extension_tab(tab)}
  end

  def handle_params(params, uri, socket) do
    route_tab(params, uri, assign(socket, requested_extension_tab: nil, extension_tab: nil))
  end

  defp route_tab(%{"tab" => "people_access"}, _uri, socket) do
    {:noreply, socket |> assign(:active_tab, :people_access) |> load_people_access_form()}
  end

  defp route_tab(%{"tab" => "web_browsing"}, _uri, socket) do
    {:noreply, socket |> assign(:active_tab, :web_browsing) |> load_web_browsing_settings()}
  end

  defp route_tab(%{"tab" => "telemetry"}, _uri, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, :telemetry)
     |> assign(:studio_running, StudioRuntime.running?())}
  end

  defp route_tab(%{"tab" => "llm"}, _uri, socket) do
    {:noreply, push_patch(socket, to: ~p"/bo/system-config?tab=rag")}
  end

  defp route_tab(%{"tab" => tab}, _uri, socket) when tab in ~w(rag embedding image_to_text) do
    {:noreply,
     socket
     |> assign(:active_tab, :rag)
     |> load_rag_forms()
     |> load_operation_forms([:translation, :reranking])}
  end

  defp route_tab(%{"tab" => "global"}, _uri, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, :global)
     |> load_grpc_limit()
     |> load_operation_forms([:small, :decision, :transcription])}
  end

  defp route_tab(%{"tab" => tab}, _uri, socket)
       when tab in ~w(ai_credentials auth_credentials outbound_http mcps global skills telemetry) do
    {:noreply, assign(socket, :active_tab, String.to_existing_atom(tab))}
  end

  defp route_tab(_params, _uri, socket) do
    {:noreply, assign(socket, :active_tab, :ai_credentials)}
  end

  # ── Tab navigation ─────────────────────────────────────────────────────

  def handle_event("start_jido_studio", _params, socket) do
    case StudioRuntime.start(socket.assigns.current_user) do
      :ok ->
        Phoenix.PubSub.broadcast(Zaq.PubSub, "bo:studio_runtime", :studio_runtime_started)

        {:noreply,
         socket
         |> assign(:studio_running, StudioRuntime.running?())
         |> put_flash(:info, "Jido Studio started on this BO node. Restart ZAQ to turn off.")}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, "Only administrators can enable Jido Studio.")}

      {:error, reason} ->
        Logger.warning("Jido Studio startup failed: #{inspect(reason)}")

        {:noreply,
         socket
         |> assign(:studio_running, StudioRuntime.running?())
         |> put_flash(
           :error,
           "Jido Studio could not be started. Check the server logs and retry."
         )}
    end
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, push_patch(socket, to: ~p"/bo/system-config?tab=#{tab}")}
  end

  def handle_event("retry_people_access_config", _params, socket) do
    {:noreply, load_people_access_form(socket)}
  end

  def handle_event(event, _params, %{assigns: %{people_access_config: nil}} = socket)
      when event in ["validate_people_access_config", "save_people_access_config"] do
    {:noreply, socket}
  end

  def handle_event("validate_people_access_config", params, socket) do
    {:noreply, assign_people_access_form(socket, Map.get(params, "people_access_config"))}
  end

  def handle_event("save_people_access_config", params, socket) do
    attrs = Map.get(params, "people_access_config")
    socket = assign_people_access_form(socket, attrs)

    case dispatch_engine(:system_config_save_people_access_config, %{attrs: attrs}) do
      {:ok, %PeopleAccessConfig{} = config} ->
        {:noreply,
         socket
         |> put_people_access_config(config)
         |> put_flash(:info, "People access settings saved")}

      {:error, %Ecto.Changeset{data: %PeopleAccessConfig{}} = changeset} ->
        {:noreply, assign(socket, :people_access_form, to_form(changeset, action: :validate))}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not save People access settings. Your edits are retained; try again."
         )}
    end
  end

  def handle_event("save_skill_resource_config", %{"skill_resources" => attrs}, socket) do
    case engine_save_skill_resource_config(attrs) do
      {:ok, config} ->
        {:noreply,
         socket
         |> assign(:skill_resource_config, config)
         |> put_flash(:info, "Skills resource settings saved")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Failed to save Skills resource settings: #{inspect(reason)}")}
    end
  end

  def handle_event("save_web_browsing_config", %{"web_browsing" => attrs}, socket) do
    case dispatch_engine(:system_config_save_web_browsing_config, %{attrs: attrs}) do
      {:ok, %WebBrowsingConfig{} = config} ->
        {:noreply,
         socket
         |> assign(:web_browsing_config, config)
         |> put_flash(
           :info,
           "Web browsing settings saved. Restart Agent containers if allowed domains changed."
         )}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(
           :web_browsing_config,
           Map.put(
             socket.assigns.web_browsing_config,
             :allowed_domains,
             Map.get(attrs, "allowed_domains", "")
           )
         )
         |> put_flash(
           :error,
           "Could not save Web browsing settings. Check the allowed domains and destination; your edits are retained."
         )}
    end
  end

  def handle_event("open_web_browsing_folder_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:web_browsing_folder_modal, true)
     |> assign(:web_browsing_folder_stack, DataSourceBrowser.reset_stack())
     |> load_web_browsing_folder_entries(nil)}
  end

  def handle_event("clear_web_browsing_folder", _params, socket) do
    config =
      Enum.reduce(
        [:provider, :config_id, :scope_id, :folder_id, :folder_path],
        socket.assigns.web_browsing_config,
        &Map.put(&2, &1, nil)
      )

    {:noreply, assign(socket, :web_browsing_config, config)}
  end

  def handle_event(
        "switch_source",
        %{"source" => "source:" <> source_id},
        %{assigns: %{web_browsing_folder_modal: true}} = socket
      )
      when source_id != "" do
    if Enum.any?(socket.assigns.web_browsing_sources, &(&1.id == source_id)) do
      {:noreply,
       socket
       |> assign(:web_browsing_source_id, source_id)
       |> assign(:web_browsing_folder_stack, DataSourceBrowser.reset_stack())
       |> load_web_browsing_folder_entries(nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("web_browsing_folder_navigate", %{"id" => id}, socket) do
    stack =
      DataSourceBrowser.enter_folder(
        socket.assigns.web_browsing_folder_stack,
        socket.assigns.web_browsing_folder_entries,
        id
      )

    {:noreply,
     socket
     |> assign(:web_browsing_folder_stack, stack)
     |> load_web_browsing_folder_entries((List.last(stack) || %{})[:id])}
  end

  def handle_event("web_browsing_folder_up", _params, socket) do
    stack = DataSourceBrowser.up_stack(socket.assigns.web_browsing_folder_stack)

    {:noreply,
     socket
     |> assign(:web_browsing_folder_stack, stack)
     |> load_web_browsing_folder_entries((List.last(stack) || %{})[:id])}
  end

  def handle_event("confirm_web_browsing_folder", _params, socket) do
    source = active_web_browsing_source(socket.assigns)

    case source do
      nil ->
        {:noreply, assign(socket, :web_browsing_folder_error, "Choose a data source first")}

      source ->
        folder =
          DataSourceBrowser.current_folder(source, socket.assigns.web_browsing_folder_stack)

        config =
          socket.assigns.web_browsing_config
          |> Map.put(:provider, source.provider)
          |> Map.put(:config_id, source.config_id)
          |> Map.put(:scope_id, source.scope_id)
          |> Map.put(:folder_id, folder.id)
          |> Map.put(:folder_path, folder.path)

        {:noreply,
         socket
         |> assign(:web_browsing_config, config)
         |> assign(:web_browsing_folder_modal, false)}
    end
  end

  def handle_event("open_skill_resource_folder_modal", _params, socket) do
    {:noreply, open_skill_resource_folder_modal(socket)}
  end

  def handle_event(
        "close_modal",
        _params,
        %{assigns: %{web_browsing_new_folder_modal: true}} = socket
      ) do
    {:noreply, assign(socket, web_browsing_new_folder_modal: false, modal_error: nil)}
  end

  def handle_event(
        "close_modal",
        _params,
        %{assigns: %{web_browsing_folder_modal: true}} = socket
      ) do
    {:noreply,
     assign(socket, web_browsing_folder_modal: false, web_browsing_new_folder_modal: false)}
  end

  def handle_event(
        "show_new_folder_modal",
        _params,
        %{assigns: %{web_browsing_folder_modal: true}} = socket
      ) do
    {:noreply,
     assign(socket, web_browsing_new_folder_modal: true, modal_name: "", modal_error: nil)}
  end

  def handle_event(
        "create_folder",
        %{"name" => name},
        %{assigns: %{web_browsing_new_folder_modal: true}} = socket
      ) do
    {:noreply, create_web_browsing_folder(socket, name)}
  end

  def handle_event("switch_source", %{"source" => "source:" <> source_id}, socket)
      when source_id != "" do
    {:noreply, switch_skill_resource_source(socket, source_id)}
  end

  def handle_event(
        "close_modal",
        _params,
        %{assigns: %{skill_resource_new_folder_modal: true}} = socket
      ) do
    {:noreply, assign(socket, skill_resource_new_folder_modal: false, modal_error: nil)}
  end

  def handle_event(
        "close_modal",
        _params,
        %{assigns: %{skill_resource_folder_modal: true}} = socket
      ) do
    {:noreply,
     assign(socket, skill_resource_folder_modal: false, skill_resource_new_folder_modal: false)}
  end

  def handle_event("skill_resource_folder_navigate", %{"id" => id}, socket) do
    {:noreply, navigate_skill_resource_folder(socket, id)}
  end

  def handle_event("skill_resource_folder_up", _params, socket) do
    {:noreply, navigate_skill_resource_folder_up(socket)}
  end

  def handle_event(
        "show_new_folder_modal",
        _params,
        %{assigns: %{skill_resource_folder_modal: true}} = socket
      ) do
    {:noreply,
     assign(socket, skill_resource_new_folder_modal: true, modal_name: "", modal_error: nil)}
  end

  def handle_event(
        "create_folder",
        %{"name" => name},
        %{assigns: %{skill_resource_new_folder_modal: true}} = socket
      ) do
    {:noreply, create_skill_resource_folder(socket, name)}
  end

  def handle_event("confirm_skill_resource_folder", _params, socket) do
    folder = current_skill_resource_folder(socket.assigns)
    source = active_skill_resource_source(socket.assigns)

    config =
      socket.assigns.skill_resource_config
      |> Map.put(:provider, source.provider)
      |> Map.put(:config_id, source.config_id)
      |> Map.put(:scope_id, source.scope_id)
      |> Map.put(:folder_id, folder.id)
      |> Map.put(:folder_path, folder.path)

    {:noreply,
     socket
     |> assign(:skill_resource_config, config)
     |> assign(:skill_resource_folder_modal, false)}
  end

  def handle_event("oauth_popup_result", _params, socket) do
    {:noreply,
     socket
     |> assign(:oauth_claim_modal, false)
     |> assign(:oauth_claim_url, nil)
     |> load_ai_grants()
     |> put_flash(:info, "OAuth2 grant flow completed.")}
  end

  def handle_event("close_oauth_claim", _params, socket) do
    {:noreply, OAuthPopupUI.close(socket)}
  end

  def handle_event("oauth_popup_blocked", _params, socket) do
    {:noreply, OAuthPopupUI.blocked(socket)}
  end

  def handle_event("open_connect_grants", %{"id" => id}, socket) do
    credential =
      Enum.find(socket.assigns.connect_credentials, &(to_string(&1.id) == to_string(id)))

    {:noreply,
     socket
     |> assign(:selected_connect_credential, credential)
     |> reload_selected_connect_grants(credential)
     |> assign(:connect_grants_modal, true)}
  end

  def handle_event("edit_connect_credential", %{"id" => id}, socket) do
    case engine_connect_fetch_credential(id) do
      {:ok, credential} ->
        default_scopes = data_source_oauth_default_scopes(credential.provider)

        changeset =
          credential
          |> engine_connect_change_credential(%{})
          |> maybe_prefill_scopes(default_scopes)

        {:noreply,
         socket
         |> assign(:connect_credential_action, :edit)
         |> ConnectCredentialEvents.apply_changeset(changeset)
         |> assign(:connect_credential_errors, [])
         |> assign(:connect_default_scopes_text, Enum.join(default_scopes, ", "))
         |> assign(:connect_credential_modal, true)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Credential not found.")}
    end
  end

  def handle_event("close_connect_credential_modal", _params, socket) do
    {:noreply, ConnectCredentialEvents.close_modal(socket)}
  end

  def handle_event("restore_connect_credential_scopes_defaults", _params, socket) do
    credential = socket.assigns.connect_credential_changeset.data
    default_scopes = ConnectHelpers.parse_scope_list(socket.assigns.connect_default_scopes_text)

    changeset =
      engine_connect_change_credential(credential, %{"scopes" => default_scopes})
      |> Map.put(:action, :validate)

    {:noreply,
     ConnectCredentialEvents.apply_changeset_with_errors(socket, changeset, &format_errors/1)}
  end

  def handle_event("validate_connect_credential", %{"credential" => params}, socket) do
    credential = socket.assigns.connect_credential_changeset.data

    changeset =
      credential
      |> engine_connect_change_credential(
        ConnectHelpers.sanitize_credential_params(params, credential.metadata)
      )
      |> Map.put(:action, :validate)

    {:noreply,
     ConnectCredentialEvents.apply_changeset_with_errors(socket, changeset, &format_errors/1)}
  end

  def handle_event("save_connect_credential", %{"credential" => params}, socket) do
    credential = socket.assigns.connect_credential_changeset.data

    case engine_connect_update_credential(
           credential,
           ConnectHelpers.sanitize_credential_params(params, credential.metadata)
         ) do
      {:ok, _updated} ->
        {:noreply,
         socket
         |> ConnectCredentialEvents.close_modal()
         |> load_connect_credentials()
         |> put_flash(:info, "Credential updated.")}

      {:error, changeset} ->
        {:noreply,
         ConnectCredentialEvents.apply_changeset_with_errors(socket, changeset, &format_errors/1)}
    end
  end

  def handle_event("close_connect_grants_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:connect_grants_modal, false)
     |> assign(:selected_connect_credential, nil)
     |> assign(:selected_connect_grants, [])
     |> assign(:selected_connect_refresh_schedule, %{})}
  end

  def handle_event("delete_connect_grant", %{"id" => id}, socket) do
    credential = socket.assigns.selected_connect_credential

    case ConnectEvents.run_grant_action(
           socket.assigns.selected_connect_grants,
           id,
           fn grant -> engine_connect_delete_grant(credential.id, grant.id) end
         ) do
      :not_found ->
        {:noreply, put_flash(socket, :error, "Grant not found.")}

      {:ok, _grant, _result} ->
        {:noreply,
         socket
         |> put_flash(:info, "Grant erased.")
         |> reload_selected_connect_grants(credential)}

      {:error, _grant, _error} ->
        {:noreply, put_flash(socket, :error, "Unable to erase grant.")}

      {:other, _grant, _other} ->
        {:noreply, put_flash(socket, :error, "Unable to erase grant.")}
    end
  end

  def handle_event("save_outbound_http_policy", %{"outbound_http_policy" => params}, socket) do
    params = normalize_outbound_http_policy_params(params)
    changeset = SystemOutboundHttpPolicy.changeset(engine_get_outbound_http_policy(), params)

    case engine_save_outbound_http_policy(changeset) do
      {:ok, _policy} ->
        {:noreply,
         socket
         |> load_outbound_http_policy_form()
         |> put_flash(:info, "Outbound HTTP policy saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(
           socket,
           :outbound_http_policy_form,
           to_form(Map.put(changeset, :action, :validate), as: :outbound_http_policy)
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Unable to save outbound HTTP policy.")}
    end
  end

  def handle_event("new_http_credential_provider", _params, socket) do
    {:noreply,
     socket
     |> assign(:http_credential_provider_action, :new)
     |> assign(:http_credential_provider_id, nil)
     |> load_http_credential_provider_form()
     |> assign(:http_credential_provider_modal, true)}
  end

  def handle_event("edit_http_credential_provider", %{"id" => id}, socket) do
    case engine_get_http_credential_provider!(id) do
      {:ok, provider} ->
        {:noreply,
         socket
         |> assign(:http_credential_provider_action, :edit)
         |> assign(:http_credential_provider_id, provider.id)
         |> assign(
           :http_credential_provider_form,
           to_form(engine_change_http_credential_provider(provider, %{}),
             as: :http_credential_provider
           )
         )
         |> assign(:http_credential_provider_modal, true)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "HTTP credential provider not found.")}
    end
  end

  def handle_event("close_http_credential_provider_modal", _params, socket) do
    {:noreply, assign(socket, :http_credential_provider_modal, false)}
  end

  def handle_event(
        "save_http_credential_provider",
        %{"http_credential_provider" => params},
        socket
      ) do
    params = normalize_http_credential_provider_params(params)

    result =
      case socket.assigns.http_credential_provider_action do
        :edit ->
          {:ok, provider} =
            engine_get_http_credential_provider!(socket.assigns.http_credential_provider_id)

          engine_update_http_credential_provider(provider, params)

        _ ->
          engine_create_http_credential_provider(params)
      end

    case result do
      {:ok, _provider} ->
        {:noreply,
         socket
         |> assign(:http_credential_provider_modal, false)
         |> load_http_credential_provider_form()
         |> load_http_credential_providers()
         |> put_flash(:info, "HTTP credential provider saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(
           socket,
           :http_credential_provider_form,
           to_form(Map.put(changeset, :action, :validate), as: :http_credential_provider)
         )}
    end
  end

  def handle_event("delete_http_credential_provider", %{"id" => id}, socket) do
    with {:ok, provider} <- engine_get_http_credential_provider!(id),
         {:ok, _provider} <- engine_delete_http_credential_provider(provider) do
      {:noreply,
       socket
       |> load_http_credential_providers()
       |> put_flash(:info, "HTTP credential provider deleted.")}
    else
      {:error, :referenced_by_credentials} ->
        {:noreply, put_flash(socket, :error, "Provider is still used by Auth Credentials.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Unable to delete HTTP credential provider.")}
    end
  end

  def handle_event("trigger_connect_grant_refresh", %{"id" => id}, socket) do
    credential = socket.assigns.selected_connect_credential

    case ConnectEvents.run_grant_action(
           socket.assigns.selected_connect_grants,
           id,
           fn grant -> engine_connect_schedule_refresh(credential.id, grant.id) end
         ) do
      :not_found ->
        {:noreply, put_flash(socket, :error, "Grant not found.")}

      {:ok, _grant, _result} ->
        {:noreply,
         socket
         |> put_flash(:info, "Grant refresh queued.")
         |> reload_selected_connect_grants(credential)}

      {:error, _grant, _error} ->
        {:noreply, put_flash(socket, :error, "Unable to queue grant refresh.")}

      {:other, _grant, _other} ->
        {:noreply, put_flash(socket, :error, "Unable to queue grant refresh.")}
    end
  end

  # ── Telemetry ──────────────────────────────────────────────────────────

  def handle_event("validate_telemetry", %{"telemetry_config" => params}, socket) do
    {:noreply, TelemetryEvents.validate_form(socket, engine_get_telemetry_config(), params)}
  end

  def handle_event("save_telemetry", %{"telemetry_config" => params}, socket) do
    changeset = TelemetryConfig.changeset(engine_get_telemetry_config(), params)

    case engine_save_telemetry_config(changeset) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_telemetry_form()
         |> put_flash(:info, "Telemetry settings saved.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, TelemetryEvents.apply_save_error(socket, cs)}
    end
  end

  def handle_event("save_global_default_agent", %{"global_default_agent_id" => raw_id}, socket) do
    selection = if raw_id == "none", do: :none, else: ParseUtils.parse_optional_int(raw_id)

    case engine_set_global_default_agent_id(selection) do
      :ok ->
        {:noreply,
         socket
         |> GlobalEvents.apply_default_agent_saved(engine_get_global_default_agent_id())
         |> put_flash(:info, "Global default agent saved.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Failed to save global default agent: #{inspect(reason)}")}
    end
  end

  def handle_event("save_grpc_max_message_mib", %{"grpc_max_message_mib" => mib}, socket) do
    case dispatch_engine(:system_config_set_grpc_max_message_mib, %{mib: mib}) do
      :ok ->
        {:noreply,
         socket
         |> load_grpc_limit()
         |> put_flash(:info, "gRPC message size saved. Restart each Engine node to apply it.")}

      {:error, :invalid_grpc_max_message_size} ->
        value = if is_binary(mib) or is_integer(mib), do: mib, else: ""

        {:noreply,
         socket
         |> assign(:grpc_limit_form, to_form(%{"grpc_max_message_mib" => value}))
         |> assign(:grpc_limit_error, "Enter a whole number from 1 to 4095 MiB.")}

      _error ->
        {:noreply, put_flash(socket, :error, "Failed to save gRPC message size.")}
    end
  end

  def handle_event("save_global_base_url", %{"global_base_url" => base_url}, socket) do
    case engine_set_global_base_url(base_url) do
      :ok ->
        {:noreply,
         socket
         |> GlobalEvents.apply_base_url_saved(engine_get_global_base_url())
         |> put_flash(:info, "Global base URL saved.")}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Failed to save global base URL: #{inspect(reason)}")}
    end
  end

  def handle_event("detect_timezone", %{"offset" => offset}, socket) do
    gmt = Timezone.offset_to_gmt_string(offset)

    socket =
      if is_nil(socket.assigns.global_timezone) do
        case engine_set_system_timezone(gmt) do
          :ok ->
            socket
            |> GlobalEvents.apply_timezone_saved(engine_get_system_timezone())
            |> assign(:detected_timezone, gmt)

          _ ->
            assign(socket, :detected_timezone, gmt)
        end
      else
        assign(socket, :detected_timezone, gmt)
      end

    {:noreply, socket}
  end

  def handle_event("save_global_language", %{"language" => language}, socket) do
    case engine_set_system_language(language) do
      :ok ->
        {:noreply,
         socket
         |> GlobalEvents.apply_language_saved(engine_get_system_language())
         |> put_flash(:info, "Language saved.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save language: #{inspect(reason)}")}
    end
  end

  def handle_event("save_global_timezone", %{"timezone" => timezone}, socket) do
    case engine_set_system_timezone(timezone) do
      :ok ->
        {:noreply,
         socket
         |> GlobalEvents.apply_timezone_saved(engine_get_system_timezone())
         |> put_flash(:info, "Timezone saved.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save timezone: #{inspect(reason)}")}
    end
  end

  # ── Embedding ─────────────────────────────────────────────────────────

  def handle_event("validate_retrieval", %{"retrieval_config" => params}, socket) do
    previous = socket.assigns.retrieval_form

    params =
      RetrievalEvents.adjust_fusion_weights(
        params,
        to_string(previous[:fusion_bm25_weight].value),
        to_string(previous[:fusion_vector_weight].value),
        &clamp_weight/1
      )

    cs = RetrievalConfig.changeset(engine_get_retrieval_config(), params)

    {:noreply,
     assign(socket, :retrieval_form, to_form(cs, as: :retrieval_config, action: :validate))}
  end

  def handle_event("save_retrieval", %{"retrieval_config" => params}, socket) do
    case dispatch_engine(:system_config_save_retrieval_config, %{attrs: params}) do
      {:ok, config} ->
        {:noreply,
         socket
         |> assign(
           :retrieval_form,
           to_form(RetrievalConfig.changeset(config, %{}), as: :retrieval_config)
         )
         |> put_flash(:info, "Retrieval settings saved.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply,
         assign(socket, :retrieval_form, to_form(cs, as: :retrieval_config, action: :validate))}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not save retrieval settings. Please retry.")}
    end
  end

  def handle_event(event, %{"kind" => kind, "operation_model_config" => params}, socket)
      when event in ["validate_operation_model", "save_operation_model"] and
             kind in ["translation", "small"] do
    kind = String.to_existing_atom(kind)
    action = if event == "save_operation_model", do: :save, else: :validate
    handle_operation_model(socket, kind, params, action)
  end

  def handle_event(event, %{"decision_model_config" => params}, socket)
      when event in ["validate_decision_model", "save_decision_model"] do
    action = if event == "save_decision_model", do: :save, else: :validate
    handle_operation_model(socket, :decision, params, action)
  end

  def handle_event(event, %{"transcription_model_config" => params}, socket)
      when event in ["validate_transcription_model", "save_transcription_model"] do
    action = if event == "save_transcription_model", do: :save, else: :validate
    handle_operation_model(socket, :transcription, params, action)
  end

  def handle_event(event, %{"kind" => kind, "rag_model_config" => params}, socket)
      when event in ["validate_rag_model", "save_rag_model"] and kind == "reranking" do
    action = if event == "save_rag_model", do: :save, else: :validate
    handle_operation_model(socket, :reranking, params, action)
  end

  def handle_event("unlock_embedding", _params, socket) do
    {:noreply, assign(socket, :embedding_unlock_modal, true)}
  end

  def handle_event("cancel_unlock_embedding", _params, socket) do
    {:noreply, assign(socket, :embedding_unlock_modal, false)}
  end

  def handle_event("confirm_unlock_embedding", _params, socket) do
    {:noreply, EmbeddingEvents.unlock(socket, &credential_options/0)}
  end

  def handle_event("validate_embedding", %{"embedding_config" => params}, socket) do
    params = locked_embedding_params(socket, params)
    provider_id = provider_from_credential_id(params["credential_id"])

    previous_provider =
      provider_from_credential_id(socket.assigns.embedding_form[:credential_id].value)

    previous_model = socket.assigns.embedding_form[:model].value

    params =
      adjust_embedding_params(
        params,
        params["credential_id"],
        provider_id,
        previous_provider,
        previous_model
      )
      |> then(&locked_embedding_params(socket, &1))

    changeset =
      engine_get_embedding_config()
      |> EmbeddingConfig.changeset(params)
      |> Map.put(:action, :validate)

    model_changed =
      embedding_model_changed?(params, socket.assigns.saved_model, socket.assigns.saved_dimension)

    {:noreply,
     socket
     |> assign(
       :embedding_model_options,
       embedding_model_options_for_credential_id(params["credential_id"], provider_id)
     )
     |> assign(:model_changed, model_changed)
     |> assign(:embedding_form, to_form(changeset, as: :embedding_config))}
  end

  def handle_event("save_embedding", %{"embedding_config" => params}, socket) do
    params = locked_embedding_params(socket, params)

    changed? =
      embedding_model_changed?(params, socket.assigns.saved_model, socket.assigns.saved_dimension)

    socket = assign(socket, :model_changed, changed?)

    case EmbeddingEvents.maybe_open_save_confirm(socket, params) do
      {:confirm, socket} ->
        {:noreply, socket}

      :save ->
        do_save_embedding(socket, params)
    end
  end

  def handle_event("cancel_save_embedding", _params, socket) do
    {:noreply, assign(socket, :embedding_save_confirm_modal, false)}
  end

  def handle_event("confirm_save_embedding", _params, socket) do
    do_save_embedding(
      assign(socket, :embedding_save_confirm_modal, false),
      socket.assigns.pending_embedding_params
    )
  rescue
    e ->
      {:noreply,
       socket
       |> assign(:embedding_save_confirm_modal, false)
       |> put_flash(:error, "Failed to apply embedding settings: #{Exception.message(e)}")}
  end

  # ── Image to Text ──────────────────────────────────────────────────────

  def handle_event("validate_image_to_text", %{"image_to_text_config" => params}, socket) do
    provider_id = provider_from_credential_id(params["credential_id"])

    {:noreply,
     ImageToTextEvents.validate_form(
       socket,
       engine_get_image_to_text_config(),
       params,
       provider_id,
       fn provider ->
         image_to_text_model_options_for_credential_id(params["credential_id"], provider)
       end
     )}
  end

  def handle_event("save_image_to_text", %{"image_to_text_config" => params}, socket) do
    changeset = ImageToTextConfig.changeset(engine_get_image_to_text_config(), params)

    case engine_save_image_to_text_config(changeset) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_image_to_text_form()
         |> put_flash(:info, "Image-to-Text settings saved.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, ImageToTextEvents.apply_save_error(socket, cs)}
    end
  end

  # ── AI Credentials ─────────────────────────────────────────────────────

  def handle_event("new_ai_credential", _params, socket) do
    {:noreply,
     socket
     |> assign(ai_device_attempt: nil, ai_device_policy: nil)
     |> schedule_ai_device_status(nil)
     |> AICredentialEvents.open_new_modal(&load_ai_credential_form/1)}
  end

  def handle_event("edit_ai_credential", %{"id" => id}, socket) do
    credential = engine_get_ai_provider_credential!(id)

    attempt =
      case dispatch_device(%{op: :current, credential_id: credential.connect_credential_id}) do
        {:ok, attempt} -> attempt
        _ -> nil
      end

    {:noreply,
     AICredentialEvents.open_edit_modal(
       assign(socket, ai_device_attempt: attempt, ai_device_policy: nil),
       credential,
       &engine_change_ai_provider_credential/2
     )
     |> schedule_ai_device_status(attempt)}
  end

  def handle_event("connect_ai_credential_oauth", %{"id" => id}, socket) do
    with {:ok, ai_credential} <- fetch_ai_credential(id),
         :ok <- ensure_ai_oauth_credential(ai_credential),
         {:ok, connect_credential} <- ensure_ai_connect_credential(ai_credential),
         {:ok, url} <- build_ai_oauth_claim_url(connect_credential, ai_credential) do
      {:noreply, OAuthPopupUI.open(socket, url)}
    else
      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ai_oauth_error(reason))}
    end
  end

  def handle_event("close_ai_credential_modal", _params, socket) do
    {:noreply, AICredentialEvents.close_modal(socket)}
  end

  def handle_event("connect_ai_device", _, socket) do
    with {:ok, credential} <- fetch_ai_credential(socket.assigns.ai_credential_id),
         {:ok, connect} <- ensure_ai_connect_credential(credential) do
      attrs =
        if socket.assigns.ai_device_policy,
          do: %{personal_credential_policy: socket.assigns.ai_device_policy},
          else: %{}

      {:noreply, start_ai_device(socket, connect.id, attrs)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Unable to start device sign-in.")}
    end
  end

  def handle_event("cancel_ai_device", _, socket) do
    case socket.assigns.ai_device_attempt do
      %{attempt_id: id} ->
        case dispatch_device(%{op: :cancel, attempt_id: id}) do
          {:ok, attempt} ->
            {:noreply,
             socket |> assign(ai_device_attempt: attempt) |> schedule_ai_device_status(attempt)}

          _ ->
            {:noreply, put_flash(socket, :error, "Unable to cancel device sign-in.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("open_delete_ai_credential_confirm", _params, socket) do
    {:noreply, AICredentialEvents.open_delete_confirm(socket)}
  end

  def handle_event("cancel_delete_ai_credential", _params, socket) do
    {:noreply, AICredentialEvents.cancel_delete_confirm(socket)}
  end

  def handle_event("confirm_delete_ai_credential", _params, socket) do
    result =
      AICredentialEvents.delete(
        socket.assigns.ai_credential_id,
        &engine_get_ai_provider_credential!/1,
        &engine_delete_ai_provider_credential/1
      )

    case result do
      {:ok, _credential} ->
        {:noreply,
         socket
         |> AICredentialEvents.close_modal()
         |> load_ai_credentials()
         |> load_ai_grants()
         |> assign(:model_credential_options, credential_options())
         |> load_embedding_form()
         |> load_image_to_text_form()
         |> put_flash(:info, "AI credential deleted.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> AICredentialEvents.cancel_delete_confirm()
         |> assign(
           :ai_credential_form,
           to_form(Map.put(changeset, :action, :validate), as: :ai_credential)
         )}
    end
  end

  def handle_event("validate_ai_credential", %{"ai_credential" => params}, socket) do
    previous_provider = socket.assigns.ai_credential_form[:provider].value

    params =
      AICredentialEvents.with_provider_endpoint(params, previous_provider, &provider_endpoint/1)
      |> AICredentialEvents.normalize_params()

    changeset =
      socket.assigns.ai_credential_action
      |> ai_credential_for_action(socket.assigns.ai_credential_id)
      |> engine_change_ai_provider_credential(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :ai_credential_form, to_form(changeset, as: :ai_credential))}
  end

  def handle_event(
        "save_ai_credential",
        %{"ai_credential" => params, "oauth_flow" => "device_code"},
        socket
      ) do
    params = AICredentialEvents.normalize_params(params)
    {:noreply, save_new_device_and_connect(socket, params)}
  end

  def handle_event("save_ai_credential", %{"ai_credential" => params}, socket) do
    params = AICredentialEvents.normalize_params(params)

    if staged_new_oauth_policy?(socket, params) do
      {:noreply, save_new_oauth_and_connect(socket, params)}
    else
      save_ai_credential(socket, params)
    end
  end

  # ── MCP Administration ──────────────────────────────────────────────────

  def handle_event("filter_mcp_endpoints", params, socket) do
    {:noreply, socket |> MCPEvents.apply_filters(params) |> load_mcp_endpoints()}
  end

  def handle_event("change_mcp_page", %{"page" => page}, socket) do
    {:noreply, socket |> MCPEvents.change_page(page) |> load_mcp_endpoints()}
  end

  def handle_event("new_mcp_endpoint", _params, socket) do
    {:noreply, MCPEvents.new_endpoint(socket, &load_mcp_endpoint_form/1)}
  end

  def handle_event("edit_mcp_endpoint", %{"id" => id}, socket) do
    {:noreply,
     MCPEvents.edit_endpoint(socket, id, &agent_get_mcp_endpoint!/1, &agent_change_mcp_endpoint/1)}
  end

  def handle_event("close_mcp_endpoint_modal", _params, socket) do
    {:noreply, MCPEvents.close_endpoint_modal(socket)}
  end

  def handle_event("open_delete_mcp_endpoint_confirm", _params, socket) do
    {:noreply, MCPEvents.open_delete_confirm(socket)}
  end

  def handle_event("cancel_delete_mcp_endpoint", _params, socket) do
    {:noreply, MCPEvents.cancel_delete_confirm(socket)}
  end

  def handle_event("confirm_delete_mcp_endpoint", _params, socket) do
    case MCPEvents.delete_endpoint(socket) do
      {:ok, socket, endpoint_name} ->
        {:noreply,
         socket
         |> load_mcp_endpoints()
         |> put_flash(:info, "MCP endpoint deleted (#{endpoint_name}).")}

      {:changeset, socket} ->
        {:noreply, socket}

      {:error, socket, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to delete MCP endpoint: #{reason}")}
    end
  end

  def handle_event("enable_predefined_mcp", %{"predefined_id" => predefined_id}, socket) do
    case MCPEvents.enable_predefined(
           socket,
           predefined_id,
           &agent_mcp_predefined_catalog/0,
           &agent_change_mcp_endpoint/1
         ) do
      {:ok, socket} ->
        {:noreply, socket |> load_mcp_endpoints() |> put_flash(:info, "Predefined MCP enabled.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to enable MCP: #{reason}")}
    end
  end

  def handle_event("validate_mcp_endpoint", %{"mcp_endpoint" => params}, socket) do
    {:noreply,
     MCPEvents.validate_endpoint(
       socket,
       params,
       &mcp_endpoint_for_action/2,
       &agent_change_mcp_endpoint/2
     )}
  end

  def handle_event("save_mcp_endpoint", %{"mcp_endpoint" => params}, socket) do
    case MCPEvents.save_endpoint(socket, params) do
      {:ok, socket, endpoint_name} ->
        {:noreply,
         socket
         |> load_mcp_endpoints()
         |> put_flash(:info, "MCP endpoint saved (#{endpoint_name}).")}

      {:changeset, socket} ->
        {:noreply, socket}

      {:error, socket, reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save MCP endpoint: #{reason}")}
    end
  end

  def handle_event("add_mcp_row", %{"collection" => collection}, socket) do
    {:noreply, MCPEvents.add_row(socket, collection)}
  end

  def handle_event("remove_mcp_row", %{"collection" => collection, "index" => index}, socket) do
    {:noreply, MCPEvents.remove_row(socket, collection, index)}
  end

  def handle_event("test_mcp_endpoint", %{"id" => id}, socket) do
    case MCPEvents.test_endpoint(socket, id, &mcp_module/0) do
      :ok ->
        {:noreply, put_flash(socket, :info, "MCP tools test succeeded.")}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_info({:extension_ui_catalog_changed, server}, socket),
    do: {:noreply, refresh_extension_tabs(socket, server)}

  def handle_info({:bo_authorization_changed, _scope}, socket),
    do: {:noreply, refresh_extension_tabs(socket, nil)}

  def handle_info({:ai_device_status, id, generation}, socket) do
    case DeviceSignInPolling.consume(socket, id, generation) do
      {:ok, socket} -> refresh_ai_device_status(socket, socket.assigns.ai_device_attempt)
      :stale -> {:noreply, socket}
    end
  end

  def handle_info({:ai_device_status, _id}, socket), do: {:noreply, socket}

  def handle_info(:studio_runtime_started, socket) do
    {:noreply, assign(socket, :studio_running, StudioRuntime.running?())}
  end

  # ── Private ────────────────────────────────────────────────────────────

  defp load_extension_tabs(socket, server \\ nil) do
    user = socket.assigns.current_user
    actor = Client.actor(user, socket.assigns.extension_ui_session)

    case Client.request(%{operation: :catalog}, actor, nil) do
      {:ok, _context, catalog} ->
        assign(socket,
          extension_tabs: Placements.configuration_tabs(catalog),
          extension_user: user
        )

      {:error, :unavailable} when is_pid(server) ->
        assign(socket, :extension_tabs, [])

      _unavailable ->
        assign(socket, extension_tabs: [], extension_user: nil)
    end
  end

  defp select_extension_tab(socket, id) do
    tab = Enum.find(socket.assigns.extension_tabs, &(&1.id == id))
    assign(socket, active_tab: if(tab, do: id, else: :ai_credentials), extension_tab: tab)
  end

  defp refresh_extension_tabs(socket, server) do
    socket = load_extension_tabs(socket, server)

    case socket.assigns.requested_extension_tab do
      nil ->
        socket

      id ->
        next = select_extension_tab(socket, id)

        if next.assigns.extension_tab &&
             next.assigns.extension_tab == socket.assigns.extension_tab do
          send_update(Host, id: @extension_host_id, catalog_changed: server)
        end

        next
    end
  end

  defp refresh_ai_device_status(socket, previous) do
    case dispatch_device(%{op: :status, attempt_id: previous.attempt_id}) do
      {:ok, attempt} ->
        socket =
          socket |> assign(ai_device_attempt: attempt) |> schedule_ai_device_status(attempt)

        socket =
          if attempt.status == "active", do: refresh_ai_device_success(socket), else: socket

        {:noreply, socket}

      {:error, :not_found} ->
        attempt = %{attempt_id: previous.attempt_id, status: "unavailable"}

        {:noreply,
         socket |> assign(ai_device_attempt: attempt) |> schedule_ai_device_status(attempt)}

      _ ->
        {:noreply, schedule_ai_device_status(socket, previous)}
    end
  end

  defp do_save_embedding(socket, params) do
    changeset = EmbeddingConfig.changeset(engine_get_embedding_config(), params)

    case engine_save_embedding_config(changeset) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:pending_embedding_params, nil)
         |> load_embedding_form()
         |> put_flash(:info, "Embedding settings saved.")}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply,
         socket
         |> assign(
           :embedding_form,
           to_form(Map.put(cs, :action, :validate), as: :embedding_config)
         )}
    end
  end

  defp locked_embedding_params(%{assigns: %{embedding_locked: true}} = socket, params) do
    params
    |> Map.put("model", socket.assigns.saved_model)
    |> Map.put("dimension", to_string(socket.assigns.saved_dimension))
  end

  defp locked_embedding_params(_socket, params), do: params

  defp load_telemetry_form(socket) do
    changeset = TelemetryConfig.changeset(engine_get_telemetry_config(), %{})
    assign(socket, :telemetry_form, to_form(changeset, as: :telemetry_config))
  end

  defp load_ai_credentials(socket) do
    credentials = engine_list_ai_provider_credentials()

    socket
    |> assign(:ai_credentials, credentials)
    |> assign(:ai_credentials_by_id, Map.new(credentials, &{to_string(&1.id), &1}))
    |> assign(
      :model_catalogs,
      Map.new(credentials, &{to_string(&1.id), ProviderModels.models_for_credential(&1)})
    )
  end

  defp load_ai_grants(socket) do
    grants = engine_connect_list_ai_provider_grants()
    assign(socket, :ai_grants, grants)
  end

  defp load_connect_credentials(socket) do
    assign(socket, :connect_credentials, engine_connect_list_credentials())
  end

  defp load_outbound_http_policy_form(socket) do
    changeset = SystemOutboundHttpPolicy.changeset(engine_get_outbound_http_policy(), %{})
    assign(socket, :outbound_http_policy_form, to_form(changeset, as: :outbound_http_policy))
  end

  defp load_http_credential_providers(socket) do
    assign(socket, :http_credential_providers, engine_list_http_credential_providers())
  end

  defp load_http_credential_provider_form(socket) do
    changeset = engine_change_http_credential_provider(%Zaq.System.HttpCredentialProvider{}, %{})

    assign(
      socket,
      :http_credential_provider_form,
      to_form(changeset, as: :http_credential_provider)
    )
  end

  defp load_ai_credential_form(socket) do
    changeset = engine_change_ai_provider_credential(%Zaq.System.AIProviderCredential{}, %{})
    assign(socket, :ai_credential_form, to_form(changeset, as: :ai_credential))
  end

  defp load_mcp_endpoints(socket) do
    filters = %{
      "name" => socket.assigns.mcp_filter_name,
      "type" => socket.assigns.mcp_filter_type,
      "status" => socket.assigns.mcp_filter_status
    }

    {entries, total} =
      agent_filter_mcp_endpoints(filters,
        page: socket.assigns.mcp_page,
        per_page: socket.assigns.mcp_per_page
      )

    socket
    |> assign(:mcp_endpoints, entries)
    |> assign(:mcp_total_count, total)
  end

  defp load_mcp_endpoint_form(socket) do
    changeset =
      agent_change_mcp_endpoint(%MCP.Endpoint{}, %{
        "type" => "local",
        "status" => "disabled",
        "timeout_ms" => 5000
      })

    socket
    |> assign(:mcp_endpoint_form, to_form(changeset, as: :mcp_endpoint))
    |> assign(:mcp_endpoint_rows, MCPRows.rows(%MCP.Endpoint{}))
  end

  defp mcp_endpoint_for_action(:edit, id), do: agent_get_mcp_endpoint!(id)
  defp mcp_endpoint_for_action(_, _), do: %MCP.Endpoint{}

  defp mcp_module do
    Application.get_env(:zaq, :mcp_test_module, MCP)
  end

  defp load_embedding_form(socket) do
    cfg = engine_get_embedding_config()
    provider_id = provider_from_credential_id(cfg.credential_id)
    changeset = EmbeddingConfig.changeset(cfg, %{})

    socket
    |> assign(:embedding_credential_options, credential_options())
    |> assign(
      :embedding_model_options,
      embedding_model_options_for_credential_id(cfg.credential_id, provider_id)
    )
    |> assign(:embedding_form, to_form(changeset, as: :embedding_config))
    |> assign(:embedding_locked, true)
    |> assign(:embedding_ready, engine_embedding_ready?())
    |> assign(:saved_model, cfg.model)
    |> assign(:saved_dimension, cfg.dimension)
    |> assign(:model_changed, false)
  end

  defp load_image_to_text_form(socket) do
    cfg = engine_get_image_to_text_config()
    provider_id = provider_from_credential_id(cfg.credential_id)
    changeset = ImageToTextConfig.changeset(cfg, %{})

    socket
    |> assign(:image_to_text_credential_options, credential_options())
    |> assign(
      :image_to_text_model_options,
      image_to_text_model_options_for_credential_id(cfg.credential_id, provider_id)
    )
    |> assign(:image_to_text_form, to_form(changeset, as: :image_to_text_config))
  end

  defp load_rag_forms(socket) do
    retrieval = RetrievalConfig.changeset(engine_get_retrieval_config(), %{})
    assign(socket, :retrieval_form, to_form(retrieval, as: :retrieval_config))
  end

  defp load_operation_forms(socket, kinds) do
    socket =
      assign(socket,
        operation_model_forms: %{},
        operation_model_options: %{},
        operation_model_manual: %{}
      )

    Enum.reduce(kinds, socket, fn kind, acc ->
      settings = operation_model_settings(kind)
      config = dispatch_engine(settings.get, settings.request)
      changeset = OperationModelConfig.changeset(config, %{}, settings.purpose)
      assign_operation_form(acc, kind, changeset, nil)
    end)
  end

  defp operation_model_options(socket, credential_id, purpose) do
    id = to_string(credential_id || "")
    credential = Map.get(socket.assigns.ai_credentials_by_id, id)
    models = Map.get(socket.assigns.model_catalogs, id, [])

    %{
      options:
        models
        |> Enum.filter(&operation_model_supported?(&1, purpose))
        |> Enum.map(&{&1.name || &1.id, &1.id})
        |> Enum.sort_by(&elem(&1, 0)),
      manual?: purpose != :transcription and not is_nil(credential) and models == []
    }
  end

  defp operation_model_supported?(model, :transcription),
    do: ProviderSpec.transcription_model_supported?(model)

  defp operation_model_supported?(model, purpose),
    do: OperationModelConfig.supports?(model, purpose)

  defp handle_operation_model(socket, kind, params, action) do
    previous = socket.assigns.operation_model_forms[kind]
    settings = operation_model_settings(kind)

    changed? =
      to_string(previous[:credential_id].value || "") != to_string(params["credential_id"] || "")

    params =
      if action == :validate and changed?, do: Map.put(params, "model", ""), else: params

    changeset =
      previous.source
      |> Ecto.Changeset.apply_changes()
      |> OperationModelConfig.changeset(params, settings.purpose)

    socket = assign_operation_form(socket, kind, changeset, :validate)

    if action == :save and changeset.valid?,
      do: save_operation_model(socket, kind, params),
      else: {:noreply, socket}
  end

  defp save_operation_model(socket, kind, params) do
    settings = operation_model_settings(kind)
    request = Map.put(settings.request, :attrs, params)

    case dispatch_engine(
           settings.save,
           request,
           [confidential: true],
           BOActor.build(socket.assigns.current_user)
         ) do
      {:ok, saved} ->
        {:noreply,
         socket
         |> assign_operation_form(
           kind,
           OperationModelConfig.changeset(saved, %{}, settings.purpose),
           nil
         )
         |> put_flash(:info, settings.success)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_operation_form(socket, kind, changeset, :validate)}

      _ ->
        {:noreply, put_flash(socket, :error, settings.error)}
    end
  end

  defp assign_operation_form(socket, kind, changeset, action) do
    settings = operation_model_settings(kind)
    credential_id = Ecto.Changeset.get_field(changeset, :credential_id)
    options = operation_model_options(socket, credential_id, settings.purpose)

    socket
    |> assign(
      :operation_model_forms,
      Map.put(
        socket.assigns.operation_model_forms,
        kind,
        to_form(changeset, as: settings.form_name, action: action)
      )
    )
    |> assign(
      :operation_model_options,
      Map.put(socket.assigns.operation_model_options, kind, options.options)
    )
    |> assign(
      :operation_model_manual,
      Map.put(socket.assigns.operation_model_manual, kind, options.manual?)
    )
  end

  defp operation_model_settings(kind) when kind in [:small, :translation] do
    %{
      purpose: :generation,
      form_name: :operation_model_config,
      get: :system_config_get_operation_model_config,
      save: :system_config_save_operation_model_config,
      request: %{kind: kind},
      success: "Model settings saved.",
      error: "Could not save model settings. Please retry."
    }
  end

  defp operation_model_settings(:decision) do
    %{
      purpose: :decision,
      form_name: :decision_model_config,
      get: :system_config_get_decision_model_config,
      save: :system_config_save_decision_model_config,
      request: %{},
      success: "Decision model settings saved.",
      error: "Could not save decision model settings. Please retry."
    }
  end

  defp operation_model_settings(:transcription) do
    %{
      purpose: :transcription,
      form_name: :transcription_model_config,
      get: :system_config_get_transcription_model_config,
      save: :system_config_save_transcription_model_config,
      request: %{},
      success: "Transcription model settings saved.",
      error: "Could not save transcription model settings. Please retry."
    }
  end

  defp operation_model_settings(:reranking) do
    %{
      purpose: :reranking,
      form_name: :rag_model_config,
      get: :system_config_get_rag_model_config,
      save: :system_config_save_rag_model_config,
      request: %{kind: :reranking},
      success: "RAG model settings saved. Not active in the pipeline.",
      error: "Could not save RAG model settings. Please retry."
    }
  end

  # ── Shared provider/model helpers ──────────────────────────────────────

  # Returns the base_url for any provider, or "" for "custom".
  defp provider_endpoint("custom"), do: ""

  defp provider_endpoint("zaq_router"), do: ZAQRouter.default_endpoint() || ""

  defp provider_endpoint("openai_codex"), do: "https://chatgpt.com/backend-api"

  defp provider_endpoint(provider_id) do
    provider_atom = String.to_existing_atom(provider_id)

    case LLMDB.provider(provider_atom) do
      {:ok, provider} -> provider.base_url || ""
      _ -> ""
    end
  rescue
    ArgumentError -> ""
  end

  # Returns [{display_name, provider_id_string}] for runnable ReqLLM providers whose
  # models satisfy model_filter, plus a "Custom" fallback. LLMDB remains the metadata
  # source when available; ReqLLM-only providers get local display/model fallbacks.
  defp provider_options(model_filter) do
    reqllm_options =
      provider_source_ids()
      |> Enum.reject(&provider_alias?/1)
      |> Enum.filter(&provider_visible?(&1, model_filter))
      |> Enum.map(&provider_option/1)
      |> Enum.sort_by(&elem(&1, 0))

    reqllm_options ++ [{"Custom", "custom"}]
  end

  defp provider_source_ids do
    ReqLLM.Providers.list()
    |> Kernel.++(llmdb_provider_ids())
    |> Kernel.++(zaq_router_provider_id())
    |> Enum.uniq()
  end

  defp llmdb_provider_ids do
    LLMDB.providers()
    |> Enum.map(& &1.id)
  end

  defp zaq_router_provider_id do
    case LLMDB.provider(:zaq_router) do
      {:ok, _provider} -> [:zaq_router]
      _ -> []
    end
  end

  # Returns [{model_name, model_id}] filtered by model_filter, or [] for "custom".
  defp model_options("custom", _model_filter), do: []

  defp model_options(provider_id, model_filter) do
    provider_id
    |> ProviderModels.models()
    |> Enum.filter(model_filter)
    |> Enum.map(&{&1.name || &1.id, &1.id})
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp model_options_for_credential_id(
         credential_id,
         provider_id,
         model_filter,
         option_mapper \\ &{&1.name || &1.id, &1.id}
       ) do
    credential_id
    |> credential_from_id()
    |> credential_models(provider_id)
    |> Enum.filter(model_filter)
    |> Enum.map(option_mapper)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp provider_model(_provider_id, model_id) when model_id in [nil, ""], do: nil
  defp provider_model(provider_id, model_id), do: ProviderModels.model(provider_id, model_id)

  defp credential_model(_credential_id, _provider_id, model_id) when model_id in [nil, ""],
    do: nil

  defp credential_model(credential_id, provider_id, model_id) do
    case credential_from_id(credential_id) do
      nil ->
        provider_model(provider_id, model_id)

      credential ->
        ProviderModels.model_for_credential(credential, model_id) ||
          provider_model(provider_id, model_id)
    end
  end

  defp credential_models(nil, provider_id), do: ProviderModels.models(provider_id)

  defp credential_models(credential, _provider_id),
    do: ProviderModels.models_for_credential(credential)

  defp provider_alias?(provider_id) do
    case LLMDB.provider(provider_id) do
      {:ok, provider} -> not is_nil(provider.alias_of)
      _ -> false
    end
  end

  defp provider_visible?(provider_id, model_filter) do
    provider_supported?(provider_id) or
      (show_unsupported_ai_providers?() and
         provider_has_matching_models?(provider_id, model_filter))
  end

  defp provider_supported?(provider_id) do
    reqllm_provider?(provider_id) or zaq_router_provider?(provider_id) or
      catalog_only_provider?(provider_id) or catalog_executable_provider?(provider_id)
  end

  defp catalog_executable_provider?(provider_id) do
    provider_id
    |> ProviderModels.models()
    |> Enum.any?(fn model ->
      Enum.any?([:chat, :object, :rerank, :evaluate, :transcription], fn operation ->
        match?({:ok, _}, Adapter.resolve(model, operation))
      end)
    end)
  end

  defp reqllm_provider?(provider_id),
    do: match?({:ok, _provider_module}, ReqLLM.provider(provider_id))

  defp zaq_router_provider?(:zaq_router), do: true
  defp zaq_router_provider?(_provider_id), do: false

  defp catalog_only_provider?(provider_id) do
    case LLMDB.provider(provider_id) do
      {:ok, %LLMDB.Provider{catalog_only: true}} -> true
      _ -> false
    end
  end

  defp show_unsupported_ai_providers? do
    Config.get(:zaq, :show_unsupported_ai_providers, false)
  end

  defp provider_has_matching_models?(:openai_codex, model_filter) do
    "openai_codex"
    |> model_options(model_filter)
    |> Enum.any?()
  end

  defp provider_has_matching_models?(provider_id, model_filter) do
    provider_id
    |> ProviderModels.models()
    |> Enum.any?(model_filter)
  end

  defp provider_option(:openai_codex), do: {"OpenAI Codex", "openai_codex"}

  defp provider_option(provider_id) do
    option = {provider_option_label(provider_id), Atom.to_string(provider_id)}

    if provider_supported?(provider_id) do
      option
    else
      {label, value} = option
      {label, value, "unsupported", true}
    end
  end

  defp provider_option_label(provider_id) do
    case LLMDB.provider(provider_id) do
      {:ok, provider} -> provider.name || humanize_provider_id(provider_id)
      _ -> humanize_provider_id(provider_id)
    end
  end

  defp humanize_provider_id(provider_id) do
    provider_id
    |> Atom.to_string()
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  # ── Credential helpers ──────────────────────────────────────────────────

  defp credential_options do
    engine_list_ai_provider_credentials()
    |> Enum.map(&{&1.name, Integer.to_string(&1.id)})
  end

  defp provider_from_credential_id(credential_id) when credential_id in [nil, ""], do: "custom"

  defp provider_from_credential_id(credential_id) when is_binary(credential_id) do
    case Integer.parse(credential_id) do
      {id, ""} -> provider_from_credential_id(id)
      _ -> "custom"
    end
  end

  defp provider_from_credential_id(credential_id) when is_integer(credential_id) do
    case engine_get_ai_provider_credential(credential_id) do
      %{provider: provider} when is_binary(provider) -> provider
      _ -> "custom"
    end
  end

  defp provider_from_credential_id(_), do: "custom"

  defp credential_from_id(credential_id) when credential_id in [nil, ""], do: nil

  defp credential_from_id(credential_id) when is_binary(credential_id) do
    case Integer.parse(credential_id) do
      {id, ""} -> credential_from_id(id)
      _ -> nil
    end
  end

  defp credential_from_id(credential_id) when is_integer(credential_id),
    do: engine_get_ai_provider_credential(credential_id)

  defp credential_from_id(_credential_id), do: nil

  defp ai_credential_for_action(:edit, id), do: engine_get_ai_provider_credential!(id)
  defp ai_credential_for_action(_, _), do: %Zaq.System.AIProviderCredential{}

  defp clamp_weight(val) when is_binary(val) do
    case Float.parse(val) do
      {f, _} -> f |> max(0.0) |> min(1.0) |> Float.round(2)
      :error -> 0.5
    end
  end

  defp clamp_weight(val) when is_float(val), do: val |> max(0.0) |> min(1.0) |> Float.round(2)
  defp clamp_weight(_), do: 0.5

  # ── Embedding-specific helpers ─────────────────────────────────────────

  defp embedding_model_options_for_credential_id(credential_id, provider_id),
    do: model_options_for_credential_id(credential_id, provider_id, &embedding_model?/1)

  defp embedding_provider_endpoint(provider_id), do: provider_endpoint(provider_id)

  @embedding_name_patterns ~w(embed bge e5- gte- nomic rerank)

  defp embedding_model?(m) do
    caps = m.capabilities || %{}
    embeddings = Map.get(caps, :embeddings)

    case embeddings do
      false -> false
      %{} = e when map_size(e) > 0 -> true
      true -> true
      _ -> Enum.any?(@embedding_name_patterns, &String.contains?(m.id, &1))
    end
  end

  defp embedding_model_dimension_for_credential_id(credential_id, provider_id, model_id) do
    case credential_model(credential_id, provider_id, model_id) do
      %{capabilities: %{embeddings: %{default_dimensions: d}}} when is_integer(d) -> d
      %{capabilities: %{embeddings: %{max_dimensions: d}}} when is_integer(d) -> d
      _ -> nil
    end
  end

  defp adjust_embedding_params(
         params,
         credential_id,
         provider_id,
         previous_provider,
         previous_model
       ) do
    model_id = params["model"]

    cond do
      provider_id != previous_provider ->
        params
        |> Map.put("endpoint", embedding_provider_endpoint(provider_id))
        |> Map.put("dimension", "")

      model_id != previous_model ->
        case embedding_model_dimension_for_credential_id(credential_id, provider_id, model_id) do
          nil -> params
          dim -> Map.put(params, "dimension", to_string(dim))
        end

      true ->
        params
    end
  end

  defp embedding_model_changed?(params, saved_model, saved_dimension) do
    (not is_nil(params["model"]) && params["model"] != saved_model) ||
      (params["dimension"] not in [nil, ""] &&
         params["dimension"] != to_string(saved_dimension))
  end

  # ── Image-to-Text-specific helpers ────────────────────────────────────

  defp image_to_text_model_options_for_credential_id(credential_id, provider_id),
    do:
      model_options_for_credential_id(
        credential_id,
        provider_id,
        &image_input_model?/1,
        &image_to_text_model_option/1
      )

  defp image_input_model?(m) do
    modalities = m.modalities || %{}
    input = Map.get(modalities, :input) || []
    output = Map.get(modalities, :output) || []
    :image in input and (output == [] or :text in output)
  end

  defp image_to_text_model_option(m) do
    label = m.name || m.id

    if (Map.get(m.modalities || %{}, :output) || []) == [] do
      {label, m.id, "Compatibility unconfirmed"}
    else
      {label, m.id}
    end
  end

  defp save_ai_credential(socket, params) do
    result =
      AICredentialEvents.save(
        socket.assigns.ai_credential_action,
        socket.assigns.ai_credential_id,
        params,
        &engine_get_ai_provider_credential!/1,
        &engine_update_ai_provider_credential/2,
        &engine_create_ai_provider_credential/1
      )

    case result do
      {:ok, _credential} ->
        {:noreply,
         socket
         |> AICredentialEvents.close_modal()
         |> load_ai_credentials()
         |> load_ai_grants()
         |> assign(:model_credential_options, credential_options())
         |> load_embedding_form()
         |> load_image_to_text_form()
         |> put_flash(:info, "AI credential saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(
           socket,
           :ai_credential_form,
           to_form(Map.put(changeset, :action, :validate), as: :ai_credential)
         )}
    end
  end

  defp staged_new_oauth_policy?(socket, params) do
    socket.assigns.ai_credential_action == :new and
      params["auth_kind"] == "oauth2" and
      params["personal_credential_policy"] in ["disabled", "optional"]
  end

  defp save_new_oauth_and_connect(socket, params) do
    desired_policy = params["personal_credential_policy"]

    persisted_params =
      params
      |> Map.put("personal_credential_policy", "required")
      |> mark_oauth_setup_pending()

    with {:ok, ai_credential} <- engine_create_ai_provider_credential(persisted_params),
         {:ok, connect_credential} <- ensure_ai_connect_credential(ai_credential),
         {:ok, url} <-
           build_ai_oauth_claim_url(connect_credential, ai_credential, %{
             personal_credential_policy: desired_policy
           }) do
      socket
      |> AICredentialEvents.close_modal()
      |> load_ai_credentials()
      |> load_ai_grants()
      |> OAuthPopupUI.open(url)
      |> put_flash(:info, "AI credential saved. Complete OAuth2 to apply the selected policy.")
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        assign(
          socket,
          :ai_credential_form,
          to_form(Map.put(changeset, :action, :validate), as: :ai_credential)
        )

      {:error, reason} ->
        socket
        |> AICredentialEvents.close_modal()
        |> load_ai_credentials()
        |> put_flash(:error, ai_oauth_error(reason))
    end
  end

  defp save_new_device_and_connect(socket, params) do
    profile = MapUtils.metadata_value(params["metadata"], "auth_profile")

    supported =
      Enum.any?(socket.assigns.oauth_behaviours, fn entry ->
        entry.id == profile and Map.get(entry, :device_code_supported, false)
      end)

    if socket.assigns.ai_credential_action == :new and params["auth_kind"] == "oauth2" and
         supported do
      desired_policy = params["personal_credential_policy"] || "required"

      staged =
        params |> Map.put("personal_credential_policy", "required") |> mark_oauth_setup_pending()

      create_device_definition(socket, staged, desired_policy)
    else
      put_flash(socket, :error, "This credential does not support device sign-in.")
    end
  end

  defp create_device_definition(socket, params, desired_policy) do
    case engine_create_ai_provider_credential(params) do
      {:ok, credential} ->
        socket =
          AICredentialEvents.open_edit_modal(
            socket,
            credential,
            &engine_change_ai_provider_credential/2
          )

        socket = assign(socket, ai_device_policy: desired_policy)

        case ensure_ai_connect_credential(credential) do
          {:ok, connect} ->
            start_ai_device(socket, connect.id, %{personal_credential_policy: desired_policy})

          _ ->
            put_flash(socket, :error, "Unable to start device sign-in.")
        end

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(
          socket,
          :ai_credential_form,
          to_form(Map.put(changeset, :action, :validate), as: :ai_credential)
        )

      _ ->
        put_flash(socket, :error, "Unable to create the credential.")
    end
  end

  defp start_ai_device(
         %{assigns: %{ai_device_attempt: %{status: status}}} = socket,
         _id,
         _attrs
       )
       when status in ["initializing", "pending"] do
    socket
  end

  defp start_ai_device(socket, credential_id, attrs) do
    case dispatch_device(%{op: :start, credential_id: credential_id, attrs: attrs}) do
      {:ok, attempt} ->
        socket |> assign(ai_device_attempt: attempt) |> schedule_ai_device_status(attempt)

      _ ->
        put_flash(socket, :error, "Unable to start device sign-in. Please try again.")
    end
  end

  defp schedule_ai_device_status(socket, attempt),
    do: DeviceSignInPolling.schedule(socket, attempt, :ai_device_status)

  defp dispatch_device(request) do
    Events.build_and_dispatch_invoke_event(request, :connect_device,
      node_router: node_router_module(),
      event_opts: [confidential: true]
    ).response
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp refresh_ai_device_success(socket) do
    modal_open = socket.assigns.ai_credential_modal
    credential = engine_get_ai_provider_credential!(socket.assigns.ai_credential_id)

    socket
    |> AICredentialEvents.open_edit_modal(credential, &engine_change_ai_provider_credential/2)
    |> assign(ai_device_policy: nil, ai_credential_modal: modal_open)
    |> load_ai_credentials()
    |> load_ai_grants()
  end

  defp mark_oauth_setup_pending(params) do
    metadata =
      case params["metadata"] do
        metadata when is_map(metadata) -> Map.put(metadata, "oauth_setup_pending", true)
        _ -> %{"oauth_setup_pending" => true}
      end

    Map.put(params, "metadata", metadata)
  end

  defp fetch_ai_credential(id) do
    case engine_get_ai_provider_credential(id) do
      nil -> {:error, :not_found}
      credential -> {:ok, credential}
    end
  end

  defp ensure_ai_oauth_credential(%{auth_kind: auth_kind, metadata: metadata}) do
    cond do
      not codex_oauth_metadata?(metadata) and is_nil(engine_get_global_base_url()) ->
        {:error, :missing_global_base_url}

      auth_kind != "oauth2" ->
        {:error, :unsupported_auth_mode}

      true ->
        :ok
    end
  end

  defp ensure_ai_connect_credential(%{connect_credential_id: id}) when is_integer(id),
    do: engine_connect_fetch_credential(id)

  defp ensure_ai_connect_credential(_), do: {:error, :credential_unavailable}

  defp codex_oauth_metadata?(metadata),
    do: MapUtils.metadata_value(metadata, "auth_profile") == "openai_chatgpt_codex"

  defp build_ai_oauth_claim_url(connect_credential, _ai_credential, attrs \\ %{}) do
    case dispatch_engine(:connect_oauth_start_global_configuration, %{
           credential_id: connect_credential.id,
           attrs: attrs
         }) do
      {:ok, %{authorize_url: url}} -> {:ok, url}
      other -> other
    end
  end

  defp ai_oauth_error(:missing_global_base_url),
    do: "Global base URL is required before starting OAuth2. Configure it in Global settings."

  defp ai_oauth_error(:unsupported_auth_mode),
    do: "This AI credential is not configured for OAuth2."

  defp ai_oauth_error(:not_found), do: "AI credential was not found."
  defp ai_oauth_error(reason), do: "OAuth2 grant flow could not start: #{inspect(reason)}"

  defp dispatch_engine(action, request \\ %{}, event_opts \\ [], actor \\ nil) do
    Events.build_and_dispatch_invoke_event(request, action,
      node_router: node_router_module(),
      actor: actor,
      event_opts: event_opts
    )
    |> Map.get(:response)
  end

  defp load_people_access_form(socket) do
    case dispatch_engine(:system_config_get_people_access_config) do
      {:ok, %PeopleAccessConfig{} = config} ->
        put_people_access_config(socket, config)

      {:error, {:invalid_people_access_config, _changeset}} ->
        assign(socket,
          people_access_config: nil,
          people_access_form: nil,
          people_access_load_error:
            "Stored People access settings are invalid. Correct the stored configuration and retry."
        )

      _ ->
        assign(socket,
          people_access_config: nil,
          people_access_form: nil,
          people_access_load_error:
            "People access settings are unavailable. Retry to load current settings."
        )
    end
  end

  defp put_people_access_config(socket, config) do
    assign(socket,
      people_access_config: config,
      people_access_form: to_form(PeopleAccessConfig.changeset(config, %{})),
      people_access_load_error: nil
    )
  end

  defp assign_people_access_form(socket, attrs) do
    changeset = PeopleAccessConfig.changeset(socket.assigns.people_access_config, attrs)
    assign(socket, :people_access_form, to_form(changeset, action: :validate))
  end

  defp dispatch_agent(action, request \\ %{}) do
    Event.new(request, :agent, opts: [action: action])
    |> node_router_module().dispatch()
    |> Map.get(:response)
  end

  defp dispatch_channels(action, request) do
    Event.new(request, :channels, opts: [action: action])
    |> node_router_module().dispatch()
    |> Map.get(:response)
  end

  defp node_router_module do
    Process.get({__MODULE__, :node_router_module}, Zaq.NodeRouter)
  end

  defp node_router_module_from_session(session) do
    session
    |> Map.get("system_config_node_router_module")
    |> case do
      nil -> Map.get(session, :system_config_node_router_module, Zaq.NodeRouter)
      module -> module
    end
    |> valid_node_router_module()
  end

  defp valid_node_router_module(module) when is_atom(module) do
    if function_exported?(module, :dispatch, 1), do: module, else: Zaq.NodeRouter
  end

  defp valid_node_router_module(_), do: Zaq.NodeRouter

  defp unwrap_ok!({:ok, value}), do: value
  defp unwrap_ok!(value), do: value

  defp engine_get_global_default_agent_id do
    case dispatch_engine(:system_config_get_global_default_agent_id, %{include_none: true}) do
      :none -> "none"
      id -> id
    end
  end

  defp engine_set_global_default_agent_id(id) do
    rule =
      case id do
        nil -> %{routing_mode: :clear}
        :none -> %{routing_mode: :none}
        id -> %{routing_mode: :agent, configured_agent_id: id}
      end

    case dispatch_engine(:upsert_incoming_message_routing_rules, %{rules: [rule]}) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp load_grpc_limit(socket) do
    {mib, error} =
      case dispatch_engine(:system_config_get_grpc_max_message_bytes) do
        {:ok, bytes} -> {div(bytes, 1_048_576), nil}
        {:error, :invalid_grpc_max_message_size} -> {nil, "Stored gRPC message size is invalid."}
        _ -> {nil, "Unable to load gRPC message size."}
      end

    socket
    |> assign(:grpc_limit_form, to_form(%{"grpc_max_message_mib" => mib}))
    |> assign(:grpc_limit_error, error)
  end

  defp engine_get_global_base_url,
    do: dispatch_engine(:system_config_get_global_base_url)

  defp engine_set_global_base_url(base_url),
    do: dispatch_engine(:system_config_set_global_base_url, %{base_url: base_url})

  defp engine_get_system_language,
    do: dispatch_engine(:system_config_get_system_language)

  defp engine_set_system_language(language),
    do: dispatch_engine(:system_config_set_system_language, %{language: language})

  defp engine_get_system_timezone,
    do: dispatch_engine(:system_config_get_system_timezone)

  defp engine_get_skill_resource_config,
    do: dispatch_engine(:system_config_get_skill_resource_config)

  defp engine_list_skill_resource_data_sources,
    do: dispatch_engine(:system_config_list_skill_resource_data_sources)

  defp engine_save_skill_resource_config(attrs),
    do: dispatch_engine(:system_config_save_skill_resource_config, %{attrs: attrs})

  defp load_web_browsing_settings(socket) do
    sources =
      case engine_list_skill_resource_data_sources() do
        {:ok, configs} -> Enum.flat_map(configs, &skill_resource_sources_for_config/1)
        _ -> []
      end

    case dispatch_engine(:system_config_get_web_browsing_config) do
      {:ok, %WebBrowsingConfig{} = config} ->
        source_id =
          configured_skill_resource_source_id(config) ||
            (List.first(sources) && List.first(sources).id)

        socket
        |> assign(:web_browsing_config, config)
        |> assign(:web_browsing_sources, sources)
        |> assign(:web_browsing_source_id, source_id)
        |> assign(:web_browsing_load_error, nil)

      {:error, _reason} ->
        socket
        |> assign(:web_browsing_sources, sources)
        |> assign(:web_browsing_load_error, "Could not load settings")

      _ ->
        socket
        |> assign(:web_browsing_sources, sources)
        |> assign(:web_browsing_load_error, "Could not load settings")
    end
  end

  defp active_web_browsing_source(assigns) do
    Enum.find(assigns.web_browsing_sources, &(&1.id == assigns.web_browsing_source_id))
  end

  defp load_web_browsing_folder_entries(socket, parent_id) do
    case active_web_browsing_source(socket.assigns) do
      nil ->
        assign(socket, :web_browsing_folder_entries, [])

      source ->
        case browse_source_folders(socket, source, parent_id) do
          {:ok, %{records: records}} ->
            socket
            |> assign(
              :web_browsing_folder_entries,
              DataSourceBrowser.folders_from_records(records)
            )
            |> assign(:web_browsing_folder_error, nil)

          {:error, %{message: message}} ->
            socket
            |> assign(:web_browsing_folder_entries, [])
            |> assign(:web_browsing_folder_error, "Could not load folders: #{message}")
        end
    end
  end

  defp create_web_browsing_folder(socket, name) do
    source = active_web_browsing_source(socket.assigns)
    name = String.trim(to_string(name || ""))

    cond do
      is_nil(source) ->
        assign(socket, :modal_error, "Could not create folder: no data source selected")

      name == "" ->
        assign(socket, :modal_error, "Folder name cannot be empty.")

      true ->
        params =
          DataSourceBrowser.create_folder_params(
            source,
            socket.assigns.web_browsing_folder_stack,
            name
          )

        case create_source_folder(socket, params) do
          {:ok, %{record: _record}} ->
            parent_id =
              DataSourceBrowser.current_folder(source, socket.assigns.web_browsing_folder_stack).id

            socket
            |> assign(:web_browsing_new_folder_modal, false)
            |> assign(:modal_error, nil)
            |> load_web_browsing_folder_entries(parent_id)

          {:error, reason} ->
            assign(socket, :modal_error, "Could not create folder: #{inspect(reason)}")
        end
    end
  end

  defp assign_skill_resource_picker(socket) do
    sources =
      case engine_list_skill_resource_data_sources() do
        {:ok, configs} -> Enum.flat_map(configs, &skill_resource_sources_for_config/1)
        _ -> []
      end

    source_id =
      configured_skill_resource_source_id(socket.assigns.skill_resource_config) ||
        (List.first(sources) && List.first(sources).id)

    socket
    |> assign(:skill_resource_sources, sources)
    |> assign(:skill_resource_source_id, source_id)
    |> assign(:skill_resource_folder_modal, false)
    |> assign(:skill_resource_new_folder_modal, false)
    |> assign(:skill_resource_folder_entries, [])
    |> assign(:skill_resource_folder_stack, [])
    |> assign(:skill_resource_folder_error, nil)
    |> assign(:modal_error, nil)
    |> assign(:modal_name, "")
  end

  defp open_skill_resource_folder_modal(socket) do
    socket
    |> assign(:skill_resource_folder_modal, true)
    |> assign(:skill_resource_folder_stack, [])
    |> load_skill_resource_folder_entries(nil)
  end

  defp switch_skill_resource_source(socket, source_id) do
    if Enum.any?(socket.assigns.skill_resource_sources, &(&1.id == source_id)) do
      socket
      |> assign(:skill_resource_source_id, source_id)
      |> assign(:skill_resource_folder_stack, DataSourceBrowser.reset_stack())
      |> load_skill_resource_folder_entries(nil)
    else
      socket
    end
  end

  defp navigate_skill_resource_folder(socket, id) do
    stack =
      DataSourceBrowser.enter_folder(
        socket.assigns.skill_resource_folder_stack,
        socket.assigns.skill_resource_folder_entries,
        id
      )

    socket
    |> assign(:skill_resource_folder_stack, stack)
    |> load_skill_resource_folder_entries((List.last(stack) || %{})[:id])
  end

  defp navigate_skill_resource_folder_up(socket) do
    stack = DataSourceBrowser.up_stack(socket.assigns.skill_resource_folder_stack)

    socket
    |> assign(:skill_resource_folder_stack, stack)
    |> load_skill_resource_folder_entries((List.last(stack) || %{})[:id])
  end

  defp create_skill_resource_folder(socket, name) do
    source = active_skill_resource_source(socket.assigns)
    name = String.trim(to_string(name || ""))

    cond do
      is_nil(source) ->
        assign(socket, :modal_error, "Could not create folder: no data source selected")

      name == "" ->
        assign(socket, :modal_error, "Folder name cannot be empty.")

      true ->
        do_create_skill_resource_folder(socket, source, name)
    end
  end

  defp do_create_skill_resource_folder(socket, source, name) do
    params =
      DataSourceBrowser.create_folder_params(
        source,
        socket.assigns.skill_resource_folder_stack,
        name
      )

    case create_source_folder(socket, params) do
      {:ok, %{record: _record}} ->
        parent_id = current_skill_resource_folder(socket.assigns).id

        socket
        |> assign(:skill_resource_new_folder_modal, false)
        |> assign(:modal_error, nil)
        |> assign(:skill_resource_folder_error, nil)
        |> load_skill_resource_folder_entries(parent_id)

      {:error, reason} ->
        assign(socket, :modal_error, "Could not create folder: #{inspect(reason)}")

      {:ok, other} ->
        assign(
          socket,
          :modal_error,
          "Could not create folder: unexpected response #{inspect(other)}"
        )
    end
  end

  defp load_skill_resource_folder_entries(socket, parent_id) do
    source = active_skill_resource_source(socket.assigns)

    if is_nil(source) do
      assign(socket, :skill_resource_folder_entries, [])
    else
      case browse_source_folders(socket, source, parent_id) do
        {:ok, %{records: records}} ->
          folders = DataSourceBrowser.folders_from_records(records)

          socket
          |> assign(:skill_resource_folder_entries, folders)
          |> assign(:skill_resource_folder_error, nil)

        {:error, %{message: message}} ->
          socket
          |> assign(:skill_resource_folder_entries, [])
          |> assign(:skill_resource_folder_error, "Could not load folders: #{message}")
      end
    end
  end

  defp browse_source_folders(socket, source, parent_id) do
    params = DataSourceBrowser.listing_params(source, parent_id, %{include_permissions: false})

    DataSourceEvents.list_documents(params, socket.assigns.current_user,
      node_router: node_router_module(),
      event_opts: [data_source_bridge_module: data_source_bridge_module()]
    )
  end

  defp create_source_folder(socket, params) do
    DataSourceEvents.create_document(params, socket.assigns.current_user,
      node_router: node_router_module(),
      event_opts: [data_source_bridge_module: data_source_bridge_module()]
    )
  end

  defp data_source_bridge_module do
    Application.get_env(:zaq, :ingestion_data_source_bridge_module, DataSourceBridge)
  end

  defp current_skill_resource_folder(assigns) do
    DataSourceBrowser.current_folder(
      active_skill_resource_source(assigns),
      assigns.skill_resource_folder_stack
    )
  end

  defp active_skill_resource_source(assigns) do
    Enum.find(assigns.skill_resource_sources, &(&1.id == assigns.skill_resource_source_id))
  end

  defp skill_resource_sources_for_config(config) do
    request = %{provider: config.provider, params: %{"config_id" => config.id}}

    case dispatch_channels(:data_source_list_source_scopes, request) do
      {:ok, scopes} when is_list(scopes) ->
        Enum.map(scopes, &DataSourceBrowser.source(config, &1))

      _ ->
        []
    end
  end

  defp configured_skill_resource_source_id(%{
         provider: provider,
         config_id: config_id,
         scope_id: scope_id
       })
       when not is_nil(provider) and not is_nil(config_id) and not is_nil(scope_id),
       do: DataSourceBrowser.source_id(provider, config_id, scope_id)

  defp configured_skill_resource_source_id(_), do: nil

  defp engine_set_system_timezone(timezone),
    do: dispatch_engine(:system_config_set_system_timezone, %{timezone: timezone})

  defp engine_get_telemetry_config, do: dispatch_engine(:system_config_get_telemetry_config)

  defp engine_save_telemetry_config(changeset),
    do: dispatch_engine(:system_config_save_telemetry_config, %{changeset: changeset})

  defp engine_get_retrieval_config, do: dispatch_engine(:system_config_get_retrieval_config)

  defp engine_get_embedding_config, do: dispatch_engine(:system_config_get_embedding_config)

  defp engine_save_embedding_config(changeset),
    do: dispatch_engine(:system_config_save_embedding_config, %{changeset: changeset})

  defp engine_embedding_ready?, do: dispatch_engine(:system_config_embedding_ready)

  defp engine_get_image_to_text_config,
    do: dispatch_engine(:system_config_get_image_to_text_config)

  defp engine_save_image_to_text_config(changeset),
    do: dispatch_engine(:system_config_save_image_to_text_config, %{changeset: changeset})

  defp engine_list_ai_provider_credentials,
    do: dispatch_engine(:system_config_list_ai_provider_credentials)

  defp engine_get_ai_provider_credential(id),
    do: dispatch_engine(:system_config_get_ai_provider_credential, %{id: id})

  defp engine_get_ai_provider_credential!(id) do
    case dispatch_engine(:system_config_get_ai_provider_credential_bang, %{id: id}) do
      {:ok, credential} -> credential
      _ -> raise Ecto.NoResultsError, queryable: Zaq.System.AIProviderCredential
    end
  end

  defp engine_change_ai_provider_credential(credential, attrs),
    do:
      dispatch_engine(:system_config_change_ai_provider_credential, %{
        credential: credential,
        attrs: attrs
      })

  defp engine_create_ai_provider_credential(attrs),
    do: dispatch_engine(:system_config_create_ai_provider_credential, %{attrs: attrs})

  defp engine_update_ai_provider_credential(credential, attrs),
    do:
      dispatch_engine(:system_config_update_ai_provider_credential, %{
        credential: credential,
        attrs: attrs
      })

  defp engine_delete_ai_provider_credential(credential),
    do: dispatch_engine(:system_config_delete_ai_provider_credential, %{credential: credential})

  defp engine_get_outbound_http_policy,
    do: dispatch_engine(:system_config_get_outbound_http_policy)

  defp engine_save_outbound_http_policy(changeset),
    do: dispatch_engine(:system_config_save_outbound_http_policy, %{changeset: changeset})

  defp engine_list_http_credential_providers,
    do: dispatch_engine(:system_config_list_http_credential_providers)

  defp engine_get_http_credential_provider!(id),
    do: dispatch_engine(:system_config_get_http_credential_provider_bang, %{id: id})

  defp engine_change_http_credential_provider(provider, attrs),
    do:
      dispatch_engine(:system_config_change_http_credential_provider, %{
        provider: provider,
        attrs: attrs
      })

  defp engine_create_http_credential_provider(attrs),
    do: dispatch_engine(:system_config_create_http_credential_provider, %{attrs: attrs})

  defp engine_update_http_credential_provider(provider, attrs),
    do:
      dispatch_engine(:system_config_update_http_credential_provider, %{
        provider: provider,
        attrs: attrs
      })

  defp engine_delete_http_credential_provider(provider),
    do: dispatch_engine(:system_config_delete_http_credential_provider, %{provider: provider})

  defp engine_connect_list_credentials,
    do: dispatch_engine(:system_config_connect_list_credentials)

  defp engine_connect_oauth_behaviours,
    do: dispatch_engine(:connect_oauth_behaviours)

  defp engine_connect_fetch_credential(id),
    do: dispatch_engine(:connect_fetch_credential, %{credential_id: id}, confidential: true)

  defp engine_connect_change_credential(credential, attrs),
    do:
      dispatch_engine(
        :system_config_connect_change_credential,
        %{credential: credential, attrs: attrs},
        confidential: true
      )

  defp engine_connect_update_credential(credential, attrs),
    do:
      dispatch_engine(
        :system_config_connect_update_credential,
        %{credential: credential, attrs: attrs},
        confidential: true
      )

  defp engine_connect_list_grants(credential_id),
    do: dispatch_engine(:system_config_connect_list_grants, %{credential_id: credential_id})

  defp engine_connect_list_ai_provider_grants,
    do:
      dispatch_engine(:connect_list_grants, %{
        filters: %{resource_type: "connect_credential", owner_type: "org"},
        projection: :summary
      })

  defp engine_connect_next_refresh_jobs_for_grants(grants),
    do: dispatch_engine(:system_config_connect_next_refresh_jobs_for_grants, %{grants: grants})

  defp engine_connect_delete_grant(credential_id, grant_id),
    do:
      dispatch_engine(:system_config_connect_delete_grant, %{
        credential_id: credential_id,
        grant_id: grant_id
      })

  defp engine_connect_schedule_refresh(credential_id, grant_id),
    do:
      dispatch_engine(:system_config_connect_schedule_refresh, %{
        credential_id: credential_id,
        grant_id: grant_id
      })

  defp data_source_oauth_default_scopes(provider) do
    case dispatch_channels(:data_source_oauth_default_scopes, %{provider: provider}) do
      {:ok, scopes} when is_list(scopes) -> scopes
      _ -> []
    end
  end

  defp agent_get_mcp_endpoint!(id) do
    dispatch_agent(:system_config_mcp_get_endpoint, %{id: id})
    |> unwrap_ok!()
  end

  defp agent_change_mcp_endpoint(endpoint, attrs \\ %{}),
    do: dispatch_agent(:system_config_mcp_change_endpoint, %{endpoint: endpoint, attrs: attrs})

  defp agent_filter_mcp_endpoints(filters, opts),
    do:
      dispatch_agent(:system_config_mcp_filter_endpoints, %{
        filters: filters,
        page: opts[:page],
        per_page: opts[:per_page]
      })

  defp agent_mcp_predefined_catalog,
    do: dispatch_agent(:system_config_mcp_predefined_catalog)

  defp agent_list_active_agents,
    do: dispatch_agent(:system_config_agent_list_active_agents)

  defp global_agent_options do
    agent_list_active_agents()
    |> Enum.map(fn agent -> {agent.name, agent.id} end)
  end

  defp maybe_prefill_scopes(%Ecto.Changeset{} = changeset, default_scopes)
       when is_list(default_scopes) do
    if Ecto.Changeset.get_field(changeset, :scopes, []) in [nil, []] and default_scopes != [] do
      engine_connect_change_credential(changeset.data, %{"scopes" => default_scopes})
    else
      changeset
    end
  end

  defp maybe_prefill_scopes(changeset, _), do: changeset

  defp format_errors(%Ecto.Changeset{} = changeset) do
    ZaqWeb.ChangesetErrors.format(changeset,
      join: false,
      humanize_fields: true,
      field_separator: " "
    )
  end

  defp reload_selected_connect_grants(socket, nil) do
    socket
    |> assign(:selected_connect_grants, [])
    |> assign(:selected_connect_refresh_schedule, %{})
  end

  defp reload_selected_connect_grants(socket, credential) do
    grants = engine_connect_list_grants(credential.id)
    refresh_schedule = engine_connect_next_refresh_jobs_for_grants(grants)

    socket
    |> assign(:selected_connect_grants, grants)
    |> assign(:selected_connect_refresh_schedule, refresh_schedule)
  end

  defp normalize_outbound_http_policy_params(params) do
    params
    |> Map.put("allowed_methods", split_text(params["allowed_methods_text"]))
    |> Map.put(
      "allowed_ports",
      split_text(params["allowed_ports_text"]) |> Enum.map(&parse_port/1)
    )
    |> Map.put("blacklisted_hosts", split_text(params["blacklisted_hosts_text"]))
    |> Map.put("blacklisted_ips", split_text(params["blacklisted_ips_text"]))
    |> Map.put("blacklisted_cidrs", split_text(params["blacklisted_cidrs_text"]))
    |> put_custom_authorization_schemes()
  end

  defp put_custom_authorization_schemes(%{"custom_authorization_schemes_text" => text} = params)
       when is_binary(text) do
    names = if text == "", do: [], else: String.split(text, ["\r\n", "\n"], parts: 33)
    Map.put(params, "custom_authorization_schemes", names)
  end

  defp put_custom_authorization_schemes(params), do: params

  defp normalize_http_credential_provider_params(params) do
    params
    |> Map.put("host_patterns", split_text(params["host_patterns_text"]))
    |> Map.put("metadata", decode_metadata(params["metadata_text"]))
  end

  defp parse_port(value) do
    case Integer.parse(value) do
      {port, ""} -> port
      _ -> value
    end
  end

  defp decode_metadata(value) when value in [nil, ""], do: %{}

  defp decode_metadata(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, metadata} when is_map(metadata) -> metadata
      _ -> %{}
    end
  end

  defp split_text(value) when is_binary(value) do
    value
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_text(_), do: []
end
