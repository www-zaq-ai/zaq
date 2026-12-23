# lib/zaq_web/live/bo/communication/channels_live.ex

defmodule ZaqWeb.Live.BO.Communication.ChannelsLive do
  use ZaqWeb, :live_view
  on_mount {ZaqWeb.Live.BO.Communication.ServiceGate, [:channels]}

  require Logger
  alias Zaq.Channels.{AgentRouting, Bridge}
  alias Zaq.Channels.ProviderCatalog, as: ChannelProvider
  alias Zaq.Channels.RetrievalChannel, as: RetChannel
  alias Zaq.ConnectorConfig.Settings
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.RuntimeDeps
  alias Zaq.Types.EncryptedString
  alias Zaq.Utils.ParseUtils
  alias ZaqWeb.ChangesetErrors
  alias ZaqWeb.Components.DesignSystem.ChannelConnectorCard
  alias ZaqWeb.Components.LiveUpdateSettings
  alias ZaqWeb.Helpers.Timezone
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.Communication.AgentRoutingOptions
  alias ZaqWeb.Live.BO.Communication.ChannelConfigPersistence
  alias ZaqWeb.Live.BO.Communication.IngressStatusUI
  alias ZaqWeb.Live.BO.Communication.OAuthClaimState
  alias ZaqWeb.Live.BO.Communication.OAuthPopupUI
  alias ZaqWeb.Live.BO.EngineDispatch
  alias ZaqWeb.Live.DeviceSignInPolling

  import Ecto.Query

  @pending_ingress_status_retry_ms 200
  @pending_ingress_status_max_attempts 25

  @impl true
  def mount(%{"provider" => provider}, _session, socket) do
    available = socket.assigns.service_available
    kind = socket.assigns.live_action

    label = ChannelProvider.label(provider)

    back_path =
      case kind do
        :retrieval -> ~p"/bo/channels/retrieval"
        :data_source -> ~p"/bo/channels/data_source"
        _ -> ~p"/bo/channels"
      end

    back_label =
      case kind do
        :retrieval -> "Communication Channels"
        :data_source -> "Data Sources"
        _ -> "All Channels"
      end

    configs = if(available, do: list_configs(provider), else: [])
    first_config = selected_config(configs, nil)

    {:ok,
     socket
     |> assign(:page_title, label)
     |> assign(:current_path, back_path)
     |> assign(:back_path, back_path)
     |> assign(:back_label, back_label)
     |> assign(:kind, kind)
     |> assign(:provider, provider)
     |> assign(:provider_label, label)
     |> assign(:authentication_flow, :default)
     |> assign(:linked_device, false)
     |> assign(:linked_device_modal, nil)
     |> assign(:linked_device_status, nil)
     |> assign(:configs, configs)
     |> assign(:ingress_statuses, %{})
     |> assign(:ingress_status_loading, ingress_status_loading(configs))
     |> assign(:ingress_status_refresh_attempts, 0)
     |> assign(:ingress_status_modal, nil)
     |> assign(:agent_options, AgentRoutingOptions.agent_options())
     |> assign(:provider_default_agent_value, provider_default_agent_value(first_config))
     |> assign(:selected_config_id, first_config && first_config.id)
     # config modal
     |> assign(:modal, nil)
     |> assign(:changeset, nil)
     |> assign(:form, nil)
     |> assign(:modal_errors, [])
     |> assign(:credential_modal, false)
     |> assign(:credential_changeset, nil)
     |> assign(:credential_form, nil)
     |> assign(:credential_errors, [])
     |> assign(:global_settings_path, ~p"/bo/system-config?tab=global")
     |> assign(:oauth_claim_modal, false)
     |> assign(:oauth_claim_url, nil)
     |> assign(:confirm_delete, nil)
     |> assign(:confirm_disable, nil)
     |> assign(:capability_modal_open, false)
     |> load_capabilities()
     # test connection
     |> assign(:test_config, nil)
     |> assign(:test_status, :idle)
     |> assign(:test_channel_id, "")
     # send message panel
     |> assign(:send_channel_id, "")
     |> assign(:send_message, "")
     |> assign(:send_status, :idle)
     # posts viewer
     |> assign(:posts_channel_id, "")
     |> assign(:posts, [])
     |> assign(:posts_status, :idle)
     |> assign(:posts_next_id, nil)
     |> assign(:posts_prev_id, nil)
     # clear channel
     |> assign(:clear_channel_id, "")
     |> assign(:confirm_clear, false)
     |> assign(:clear_status, :idle)
     # --- retrieval channel picker ---
     |> assign(:retrieval_channels, load_retrieval_channels(first_config))
     |> assign(:teams, [])
     |> assign(:teams_status, :idle)
     |> assign(:available_channels, [])
     |> assign(:channels_status, :idle)
     |> assign(:selected_team_id, nil)
     |> assign(:selected_team_name, nil)
     |> assign(:confirm_remove_channel, nil)
     |> assign(:connect_credentials, connect_credentials_for(kind, provider))
     |> assign(:grants_by_config, grants_by_config(kind, configs))
     |> schedule_ingress_status_refresh(configs)}
  end

  @impl true
  def handle_async({:sign_in, generation, id}, result, socket) do
    socket = DeviceSignInPolling.result(socket, generation, id, result)

    case socket.assigns.linked_device_status do
      %{status: "connected"} ->
        # Pairing can finish after the initial ingress retry budget is exhausted.
        {:noreply,
         socket
         |> assign(:ingress_status_refresh_attempts, 0)
         |> retry_ingress_status_refresh()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async(:ingress_statuses, result, socket) do
    {:noreply,
     socket
     |> IngressStatusUI.apply_async_result(result)
     |> maybe_schedule_pending_ingress_status_refresh()}
  end

  @impl true
  def handle_info({:sign_in_tick, generation, tick}, socket),
    do: {:noreply, DeviceSignInPolling.tick(socket, generation, tick)}

  def handle_info(:refresh_pending_ingress_statuses, socket) do
    {:noreply, retry_ingress_status_refresh(socket)}
  end

  # -------------------------------------------------------------------------
  # Guard — ignore all events when service is unavailable
  # -------------------------------------------------------------------------

  @impl true
  def handle_event(_event, _params, %{assigns: %{service_available: false}} = socket) do
    {:noreply, socket}
  end

  def handle_event(
        "cancel_linked_device_connection",
        _,
        %{assigns: %{linked_device_modal: %{config_id: id, cancel_connection: true}}} = socket
      )
      when is_integer(id) do
    with true <- BOActor.super_admin?(socket.assigns.current_user),
         %ChannelConfig{archived_at: nil} = config <- Repo.get(ChannelConfig, id),
         true <-
           config.provider == socket.assigns.provider and
             config.kind == to_string(socket.assigns.kind) do
      {:noreply, socket} =
        if config.enabled, do: toggle_active_config(socket, config), else: {:noreply, socket}

      if Repo.get!(ChannelConfig, id).enabled,
        do: {:noreply, socket},
        else: {:noreply, close_linked_device(socket)}
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, "Cannot cancel this connection. Refresh and try again.")}
    end
  end

  def handle_event("cancel_linked_device_connection", _, socket), do: {:noreply, socket}

  def handle_event("close_linked_device", _, socket), do: {:noreply, close_linked_device(socket)}

  def handle_event("confirm_linked_device", _, socket),
    do: {:noreply, DeviceSignInPolling.request(socket, :confirm)}

  def handle_event("retry_linked_device", _, socket),
    do: {:noreply, DeviceSignInPolling.request(socket, :retry)}

  def handle_event("oauth_popup_result", _params, socket) do
    configs = list_configs(socket.assigns.provider)

    {:noreply,
     socket
     |> assign(:oauth_claim_modal, false)
     |> assign(:oauth_claim_url, nil)
     |> assign(:configs, configs)
     |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
     |> schedule_ingress_status_refresh(configs)
     |> put_flash(:info, "OAuth2 grant flow completed.")}
  end

  def handle_event("open_oauth_claim", %{"url" => url}, socket) when is_binary(url) do
    {:noreply, OAuthPopupUI.open(socket, url)}
  end

  def handle_event("close_oauth_claim", _params, socket) do
    {:noreply, OAuthPopupUI.close(socket)}
  end

  def handle_event("oauth_popup_blocked", _params, socket) do
    {:noreply, OAuthPopupUI.blocked(socket)}
  end

  # -------------------------------------------------------------------------
  # Config CRUD events
  # -------------------------------------------------------------------------

  def handle_event("open_modal", %{"action" => "new"}, socket) do
    case request_capability_snapshot(socket.assigns.provider, %{scope: :provider}) do
      {:ok, %{resolved: %{authentication_flow: :linked_device}}} ->
        if BOActor.super_admin?(socket.assigns.current_user) do
          {:noreply, open_linked_device(socket, nil)}
        else
          {:noreply, put_flash(socket, :error, "Only super admins can link a device account.")}
        end

      _ ->
        changeset =
          ChannelConfig.changeset(%ChannelConfig{}, %{"provider" => socket.assigns.provider})

        {:noreply,
         socket
         |> assign(:modal, :new)
         |> assign(:authentication_flow, :default)
         |> assign(:changeset, changeset)
         |> assign(:form, to_form(changeset, as: :form))
         |> assign(:modal_errors, [])}
    end
  end

  def handle_event("open_modal", %{"action" => "edit", "id" => id}, socket) do
    config = Repo.get!(ChannelConfig, id)
    opts = config_changeset_options(config, %{})

    changeset =
      config
      |> ChannelConfig.changeset(%{}, opts)
      |> with_visible_token()

    {:noreply,
     socket
     |> assign(:modal, :edit)
     |> load_live_updates(config)
     |> assign(
       :authentication_flow,
       if(opts[:adapter_authentication], do: :linked_device, else: :default)
     )
     |> assign(:changeset, changeset)
     |> assign(:form, to_form(changeset, as: :form))
     |> assign(:modal_errors, [])}
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:modal, nil)
     |> assign(:changeset, nil)
     |> assign(:form, nil)
     |> assign(:modal_errors, [])
     |> assign(:credential_modal, false)
     |> assign(:credential_changeset, nil)
     |> assign(:credential_form, nil)
     |> assign(:credential_errors, [])}
  end

  def handle_event("open_new_credential", _params, socket) do
    provider = credential_provider_for(socket.assigns.provider)

    changeset =
      engine_connect_change_credential(%Credential{}, %{
        "provider" => provider,
        "auth_kind" => "oauth2",
        "request_format" => "bearer",
        "user_level" => false,
        "metadata" => %{}
      })

    {:noreply,
     open_credential_modal(socket, changeset, ensure_global_base_url_for_oauth2("oauth2"))}
  end

  def handle_event("close_credential_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:credential_modal, false)
     |> assign(:credential_changeset, nil)
     |> assign(:credential_form, nil)
     |> assign(:credential_errors, [])}
  end

  def handle_event("validate_credential", %{"credential" => params}, socket) do
    changeset =
      %Credential{}
      |> engine_connect_change_credential(credential_params_for_create(params, socket))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:credential_changeset, changeset)
     |> assign(:credential_form, to_form(changeset, as: :credential))
     |> assign(:credential_errors, format_errors(changeset))}
  end

  def handle_event("save_credential", %{"credential" => params}, socket) do
    params = credential_params_for_create(params, socket)

    with :ok <- ensure_global_base_url_for_oauth2(Map.get(params, "auth_kind", "oauth2")),
         {:ok, credential} <- engine_connect_create_credential(params) do
      connect_settings =
        socket.assigns.changeset
        |> Ecto.Changeset.get_field(:settings, %{})
        |> put_connect_credential_id(credential.id)

      config_changeset =
        socket.assigns.changeset
        |> Ecto.Changeset.put_change(:settings, connect_settings)

      {:noreply,
       socket
       |> assign(:credential_modal, false)
       |> assign(:credential_changeset, nil)
       |> assign(:credential_form, nil)
       |> assign(:credential_errors, [])
       |> assign(
         :connect_credentials,
         connect_credentials_for(socket.assigns.kind, socket.assigns.provider)
       )
       |> assign(:changeset, config_changeset)
       |> assign(:form, to_form(config_changeset, as: :form))
       |> put_flash(:info, "Credential created.")}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, assign(socket, :credential_errors, [message])}

      {:error, changeset} ->
        {:noreply,
         socket
         |> assign(:credential_changeset, changeset)
         |> assign(:credential_form, to_form(changeset, as: :credential))
         |> assign(:credential_errors, format_errors(changeset))}
    end
  end

  def handle_event("validate", %{"form" => params} = event, socket) do
    socket = update_live_update_draft(socket, event)
    raw_token = Map.get(params, "token")

    params =
      case socket.assigns.modal do
        :edit -> if params["token"] == "", do: Map.delete(params, "token"), else: params
        _ -> params
      end

    changeset =
      ChannelConfigPersistence.changeset(
        socket.assigns.modal,
        socket.assigns.changeset.data,
        params,
        config_changeset_options(socket.assigns.changeset.data, params)
      )
      |> maybe_validate_connect_credential_provider(socket.assigns.provider)
      |> maybe_validate_global_base_url_requirement(socket.assigns.kind, socket.assigns.provider)
      |> with_visible_token(raw_token)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:changeset, changeset)
     |> assign(:form, to_form(changeset, as: :form))}
  end

  def handle_event("save", %{"form" => params} = event, socket) do
    socket = update_live_update_draft(socket, event)

    previous_config =
      if socket.assigns.modal == :edit, do: socket.assigns.changeset.data, else: nil

    raw_token = Map.get(params, "token")

    params =
      case socket.assigns.modal do
        :edit -> if params["token"] == "", do: Map.delete(params, "token"), else: params
        _ -> params
      end

    result = persist_modal_configuration(socket, params)

    case result do
      {:ok, config} ->
        sync_result = sync_channel_runtime(previous_config, config)

        configs = list_configs(socket.assigns.provider)
        first_config = selected_config(configs, selected_id(socket))

        {:noreply,
         socket
         |> assign(:modal, nil)
         |> assign(:changeset, nil)
         |> assign(:form, nil)
         |> assign(:modal_errors, [])
         |> assign(:configs, configs)
         |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
         |> assign(:provider_default_agent_value, provider_default_agent_value(first_config))
         |> assign(:selected_config_id, first_config && first_config.id)
         |> assign(:retrieval_channels, load_retrieval_channels(first_config))
         |> schedule_ingress_status_refresh(configs)
         |> maybe_put_runtime_sync_flash(sync_result, "Channel config saved.")}

      {:error, reason} ->
        {:noreply, configuration_save_error(socket, reason, raw_token)}
    end
  end

  def handle_event("confirm_delete", %{"id" => id}, socket) do
    {:noreply, assign(socket, :confirm_delete, id)}
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :confirm_delete, nil)}
  end

  def handle_event("open_capabilities", _params, socket) do
    socket = if socket.assigns[:capabilities_error], do: load_capabilities(socket), else: socket
    {:noreply, assign(socket, :capability_modal_open, true)}
  end

  def handle_event("open_ingress_status", %{"id" => id}, socket) do
    case ParseUtils.parse_int_strict(id) do
      {:ok, parsed_id} ->
        config = Enum.find(socket.assigns.configs, &(&1.id == parsed_id and &1.enabled))

        if socket.assigns.linked_device and BOActor.super_admin?(socket.assigns.current_user) and
             not is_nil(config) do
          {:noreply, open_linked_device(socket, config)}
        else
          status = Map.get(socket.assigns.ingress_statuses || %{}, parsed_id)

          {:noreply,
           assign(socket, :ingress_status_modal, %{config_id: parsed_id, status: status})}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("close_ingress_status", _params, socket) do
    {:noreply, assign(socket, :ingress_status_modal, nil)}
  end

  def handle_event("close_capabilities", _params, socket) do
    {:noreply, assign(socket, :capability_modal_open, false)}
  end

  def handle_event("delete", _params, socket) do
    id = socket.assigns.confirm_delete

    request = %{
      channel_config_id: id,
      provider: socket.assigns.provider,
      kind: socket.assigns.kind
    }

    event =
      Event.new(request, :engine,
        actor: BOActor.build(socket.assigns.current_user),
        opts: [
          action: :archive_channel_connector,
          confidential: true,
          skip_permissions: BOActor.super_admin?(socket.assigns.current_user)
        ]
      )

    case NodeRouter.dispatch(event).response do
      {:ok, result} ->
        {:noreply,
         socket
         |> delete_config_success_socket()
         |> put_archive_result_flash(result, "Channel config archived.")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:confirm_delete, nil)
         |> refresh_connector_configs()
         |> put_flash(:error, "Could not delete this configuration.")}
    end
  end

  def handle_event("toggle_enabled", %{"id" => id}, socket) do
    config = Repo.get!(ChannelConfig, id)

    cond do
      config.provider != socket.assigns.provider or config.kind != to_string(socket.assigns.kind) ->
        {:noreply,
         put_flash(socket, :error, "Connector is no longer available. Refresh and try again.")}

      config.archived_at ->
        {:noreply, put_flash(socket, :error, "Archived connectors cannot be reactivated.")}

      not enable_authorized?(socket, config) ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Cannot enable this profile. Check your access and refresh before trying again."
         )}

      true ->
        case disable_policy(socket, config) do
          :proceed ->
            toggle_active_config(socket, config)

          {:confirm, message} ->
            prepare_disable_confirmation(socket, config, message)

          {:error, _} ->
            {:noreply,
             put_flash(socket, :error, "Cannot disable this profile. Refresh and try again.")}
        end
    end
  end

  def handle_event("cancel_disable", _, socket),
    do: {:noreply, assign(socket, :confirm_disable, nil)}

  def handle_event("confirm_disable", _, %{assigns: %{confirm_disable: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("confirm_disable", _, socket) do
    pending = socket.assigns.confirm_disable
    socket = assign(socket, :confirm_disable, nil)

    request = Map.put(pending.request, :enabled, false)
    set_connector_enabled(socket, request, pending.name)
  end

  def handle_event(
        "set_provider_default_agent",
        %{"config_id" => config_id, "configured_agent_id" => raw_id},
        socket
      ) do
    with {:ok, id} <- ParseUtils.parse_int_strict(config_id),
         true <- id == selected_id(socket),
         %ChannelConfig{} = config <- Repo.get(ChannelConfig, id),
         true <- config.provider == socket.assigns.provider,
         {:ok, configured_agent_id} <- AgentRouting.validate_choice(raw_id),
         {:ok, _result} <-
           upsert_incoming_routing_rule(provider_rule(config, configured_agent_id)) do
      configs = list_configs(socket.assigns.provider)
      first_config = selected_config(configs, selected_id(socket))

      {:noreply,
       socket
       |> assign(:configs, configs)
       |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
       |> assign(:provider_default_agent_value, provider_default_agent_value(first_config))
       |> assign(:selected_config_id, first_config && first_config.id)
       |> schedule_ingress_status_refresh(configs)
       |> put_flash(:info, "Provider default agent updated.")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Failed to update provider default agent.")}
    end
  end

  def handle_event(
        "set_retrieval_channel_agent",
        %{"retrieval_channel_id" => id, "configured_agent_id" => raw_id},
        socket
      ) do
    with {:ok, rc_id} <- ParseUtils.parse_int_strict(id),
         %RetChannel{} = retrieval_channel <- Repo.get(RetChannel, rc_id),
         {:ok, configured_agent_id} <- AgentRouting.validate_choice(raw_id),
         {:ok, _updated} <-
           upsert_incoming_routing_rule(
             retrieval_channel_rule(retrieval_channel, configured_agent_id)
           ) do
      config = first_enabled_config(socket)

      {:noreply,
       socket
       |> assign(:retrieval_channels, load_retrieval_channels(config))
       |> put_flash(:info, "Channel agent assignment updated.")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Failed to update channel agent assignment.")}
    end
  end

  # -------------------------------------------------------------------------
  # Test connection
  # -------------------------------------------------------------------------

  def handle_event("open_test", %{"id" => id}, socket) do
    config = Repo.get!(ChannelConfig, id)

    {:noreply,
     socket
     |> assign(:test_config, config)
     |> assign(:test_status, :idle)
     |> assign(:test_channel_id, "")}
  end

  def handle_event("close_test", _params, socket) do
    {:noreply,
     socket
     |> assign(:test_config, nil)
     |> assign(:test_status, :idle)
     |> assign(:test_channel_id, "")}
  end

  def handle_event("run_test", %{"channel_id" => channel_id}, socket) do
    config = socket.assigns.test_config
    socket = assign(socket, :test_status, :testing)

    status =
      case test_connection(config, String.trim(channel_id)) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    {:noreply, assign(socket, :test_status, status)}
  end

  # -------------------------------------------------------------------------
  # Send Message (provider-agnostic via NodeRouter)
  # -------------------------------------------------------------------------

  def handle_event("send_message", %{"channel_id" => channel_id, "message" => message}, socket) do
    socket = assign(socket, :send_status, :sending)

    provider = socket.assigns.provider

    status =
      case deliver_outgoing(provider, String.trim(channel_id), String.trim(message)) do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end

    {:noreply,
     socket
     |> assign(:send_status, status)
     |> assign(:send_channel_id, channel_id)
     |> assign(:send_message, if(status == :ok, do: "", else: message))}
  end

  def handle_event("reset_send", _params, socket) do
    {:noreply,
     socket
     |> assign(:send_status, :idle)
     |> assign(:send_message, "")}
  end

  # -------------------------------------------------------------------------
  # Mattermost: Browse Posts
  # -------------------------------------------------------------------------

  def handle_event("load_posts", %{"channel_id" => channel_id}, socket) do
    fetch_posts(socket, String.trim(channel_id), [])
  end

  def handle_event("load_older_posts", _params, socket) do
    fetch_posts(socket, socket.assigns.posts_channel_id, before: socket.assigns.posts_prev_id)
  end

  def handle_event("load_newer_posts", _params, socket) do
    fetch_posts(socket, socket.assigns.posts_channel_id, after: socket.assigns.posts_next_id)
  end

  # -------------------------------------------------------------------------
  # Clear Channel
  # -------------------------------------------------------------------------

  def handle_event("prompt_clear", %{"channel_id" => channel_id}, socket) do
    {:noreply,
     socket
     |> assign(:clear_channel_id, channel_id)
     |> assign(:confirm_clear, true)}
  end

  def handle_event("cancel_clear", _params, socket) do
    {:noreply,
     socket
     |> assign(:confirm_clear, false)
     |> assign(:clear_status, :idle)}
  end

  def handle_event("run_clear", _params, socket) do
    channel_id = socket.assigns.clear_channel_id
    socket = assign(socket, :clear_status, :clearing)

    status = mattermost_api().clear_channel(channel_id)

    {:noreply,
     socket
     |> assign(:clear_status, status)
     |> assign(:confirm_clear, false)}
  end

  # -------------------------------------------------------------------------
  # Retrieval Channel Picker
  # -------------------------------------------------------------------------

  def handle_event("select_retrieval_config", %{"config_id" => id}, socket) do
    config =
      case ParseUtils.parse_int_strict(id) do
        {:ok, parsed_id} ->
          Enum.find(socket.assigns.configs, &(&1.id == parsed_id and &1.enabled))

        _ ->
          nil
      end

    {:noreply,
     socket
     |> assign(:selected_config_id, config && config.id)
     |> assign(:provider_default_agent_value, provider_default_agent_value(config))
     |> assign(:retrieval_channels, load_retrieval_channels(config))
     |> assign(:teams, [])
     |> assign(:teams_status, :idle)
     |> assign(:available_channels, [])
     |> assign(:selected_team_id, nil)
     |> assign(:selected_team_name, nil)}
  end

  def handle_event("fetch_teams", _params, socket) do
    socket = assign(socket, :teams_status, :loading)

    with %ChannelConfig{} = cfg <- first_enabled_config(socket),
         {:ok, teams} <- mattermost_api().list_teams(cfg) do
      teams_status = if teams == [], do: :empty, else: :ok

      {:noreply,
       socket
       |> assign(:teams, teams)
       |> assign(:teams_status, teams_status)
       |> assign(:available_channels, [])
       |> assign(:channels_status, :idle)
       |> assign(:selected_team_id, nil)
       |> assign(:selected_team_name, nil)}
    else
      nil ->
        {:noreply,
         socket
         |> assign(:teams_status, :idle)
         |> put_flash(:error, "No enabled Mattermost config found.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:teams, [])
         |> assign(:teams_status, {:error, reason})}
    end
  end

  def handle_event("select_team", %{"team_id" => team_id, "team_name" => team_name}, socket) do
    config = first_enabled_config(socket)

    case config do
      nil ->
        {:noreply, put_flash(socket, :error, "No enabled Mattermost config found.")}

      %ChannelConfig{} = cfg ->
        socket =
          socket
          |> assign(:selected_team_id, team_id)
          |> assign(:selected_team_name, team_name)
          |> assign(:channels_status, :loading)

        {:noreply, fetch_and_assign_channels(socket, cfg, team_id)}
    end
  end

  def handle_event("refresh_channels", _params, socket) do
    config = first_enabled_config(socket)

    case {config, socket.assigns.selected_team_id} do
      {nil, _team_id} ->
        {:noreply, put_flash(socket, :error, "No enabled Mattermost config found.")}

      {%ChannelConfig{} = cfg, team_id} when is_binary(team_id) and team_id != "" ->
        socket = assign(socket, :channels_status, :loading)
        {:noreply, fetch_and_assign_channels(socket, cfg, team_id)}

      _ ->
        {:noreply, put_flash(socket, :error, "Select a Mattermost team first.")}
    end
  end

  def handle_event("add_channel", %{"channel-id" => ch_id, "channel-name" => ch_name}, socket) do
    config = first_enabled_config(socket)

    case config do
      nil ->
        {:noreply, put_flash(socket, :error, "No enabled Mattermost config found.")}

      %ChannelConfig{} = cfg ->
        attrs = %{
          channel_config_id: cfg.id,
          channel_id: ch_id,
          channel_name: ch_name,
          team_id: socket.assigns.selected_team_id,
          team_name: socket.assigns.selected_team_name,
          active: true
        }

        {:noreply, insert_retrieval_channel(socket, cfg, attrs, ch_id, ch_name)}
    end
  end

  def handle_event("toggle_channel_active", %{"id" => id}, socket) do
    rc = Repo.get!(RetChannel, id)

    rc
    |> Ecto.Changeset.change(active: !rc.active)
    |> Repo.update!()

    config = first_enabled_config(socket)
    sync_result = sync_provider_runtime(config)

    {:noreply,
     socket
     |> assign(:retrieval_channels, load_retrieval_channels(config))
     |> maybe_put_runtime_sync_flash(
       sync_result,
       "#{rc.channel_name} #{if rc.active, do: "paused", else: "activated"}."
     )}
  end

  def handle_event("confirm_remove_channel", %{"id" => id}, socket) do
    {:noreply, assign(socket, :confirm_remove_channel, id)}
  end

  def handle_event("cancel_remove_channel", _params, socket) do
    {:noreply, assign(socket, :confirm_remove_channel, nil)}
  end

  def handle_event("remove_channel", _params, socket) do
    id = socket.assigns.confirm_remove_channel
    rc = Repo.get!(RetChannel, id)
    Repo.delete!(rc)

    config = first_enabled_config(socket)
    sync_result = sync_provider_runtime(config)

    {:noreply,
     socket
     |> assign(:confirm_remove_channel, nil)
     |> assign(:retrieval_channels, load_retrieval_channels(config))
     |> maybe_put_runtime_sync_flash(sync_result, "#{rc.channel_name} removed.")}
  end

  # -------------------------------------------------------------------------
  # Fetch bot identity
  # -------------------------------------------------------------------------

  def handle_event("fetch_bot_identity", _params, socket) do
    changeset = socket.assigns.changeset
    url = Ecto.Changeset.get_field(changeset, :url)
    token = Ecto.Changeset.get_field(changeset, :token) |> EncryptedString.decrypt!()

    cond do
      is_nil(url) or url == "" ->
        {:noreply, put_flash(socket, :error, "URL is required to fetch the bot identity.")}

      is_nil(token) or token == "" ->
        {:noreply, put_flash(socket, :error, "Token is required to fetch the bot identity.")}

      true ->
        case mattermost_api().fetch_bot_identity(url, token) do
          {:ok, %{id: user_id, username: username}} ->
            settings = Ecto.Changeset.get_field(changeset, :settings) || %{}

            new_settings =
              settings
              |> Map.put_new("jido_chat", %{})
              |> put_in(["jido_chat", "bot_user_id"], user_id)
              |> put_in(["jido_chat", "bot_name"], username)

            new_cs = Ecto.Changeset.put_change(changeset, :settings, new_settings)
            {:noreply, assign(socket, changeset: new_cs, form: to_form(new_cs, as: :form))}

          {:error, reason} ->
            {:noreply,
             put_flash(socket, :error, "Failed to fetch bot identity: #{inspect(reason)}")}
        end
    end
  end

  # -------------------------------------------------------------------------
  # Private
  # -------------------------------------------------------------------------

  defp fetch_posts(socket, channel_id, cursor_opts) do
    socket = assign(socket, :posts_status, :loading)
    {status, posts, next_id, prev_id} = do_fetch_posts(channel_id, cursor_opts)

    {:noreply,
     socket
     |> assign(:posts_status, status)
     |> assign(:posts, posts)
     |> assign(:posts_channel_id, channel_id)
     |> assign(:posts_next_id, next_id)
     |> assign(:posts_prev_id, prev_id)}
  end

  defp do_fetch_posts(channel_id, cursor_opts) do
    case ChannelConfig.get_by_channel_id("mattermost", channel_id) ||
           ChannelConfig.get_by_provider("mattermost") do
      nil -> {:error, [], nil, nil}
      %ChannelConfig{} = cfg -> fetch_posts_from_config(cfg, channel_id, cursor_opts)
    end
  end

  defp fetch_posts_from_config(cfg, channel_id, cursor_opts) do
    headers = [{"authorization", "Bearer #{cfg.token}"}]
    params = [{:per_page, 20} | Keyword.take(cursor_opts, [:before, :after])]

    case http_client().get(
           "#{cfg.url}/api/v4/channels/#{channel_id}/posts",
           headers: headers,
           params: params
         ) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        {posts, next_id, prev_id} = parse_posts_response(body)
        {:ok, posts, next_id, prev_id}

      {:ok, %Req.Response{status: status}} ->
        {:error, "HTTP #{status}", nil, nil}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error, inspect(reason), nil, nil}

      {:error, reason} ->
        {:error, inspect(reason), nil, nil}
    end
  end

  defp parse_posts_response(body) do
    decoded = decode_posts_body(body)
    posts_map = decoded["posts"] || %{}

    all_posts =
      (decoded["order"] || [])
      |> Enum.map(&posts_map[&1])
      |> Enum.reject(&is_nil/1)

    replies_by_root = build_replies_by_root(all_posts)
    nested_reply_ids = build_nested_reply_ids(all_posts)

    posts =
      all_posts
      |> Enum.reject(fn p ->
        blank = String.trim(p["message"] || "") == ""
        is_nested_reply = MapSet.member?(nested_reply_ids, p["id"])
        (blank and not Map.has_key?(replies_by_root, p["id"])) or is_nested_reply
      end)
      |> Enum.map(fn p -> {p, Map.get(replies_by_root, p["id"], [])} end)

    {posts, decoded["next_post_id"], decoded["prev_post_id"]}
  end

  defp build_replies_by_root(all_posts) do
    all_posts
    |> Enum.filter(&((&1["root_id"] || "") != ""))
    |> Enum.group_by(& &1["root_id"])
    |> Map.new(fn {k, v} -> {k, Enum.reverse(v)} end)
  end

  defp build_nested_reply_ids(all_posts) do
    batch_ids = MapSet.new(all_posts, & &1["id"])

    all_posts
    |> Enum.filter(fn p ->
      root = p["root_id"] || ""
      root != "" and MapSet.member?(batch_ids, root)
    end)
    |> MapSet.new(& &1["id"])
  end

  defp config_changeset_options(%ChannelConfig{id: id} = config, params) when is_integer(id) do
    capability_params = if config.enabled, do: %{config_id: id}, else: %{scope: :provider}

    same_identity? =
      Map.get(params, "provider", config.provider) == config.provider and
        Map.get(params, "kind", config.kind) == config.kind

    with true <- same_identity?,
         {:ok, %{resolved: %{authentication_flow: :linked_device}}} <-
           request_capability_snapshot(config.provider, capability_params) do
      [adapter_authentication: true]
    else
      _ -> []
    end
  end

  defp config_changeset_options(_config, _params), do: []

  defp list_configs(provider) do
    ChannelConfig
    |> where([c], c.provider == ^provider and is_nil(c.archived_at))
    |> order_by(asc: :name)
    |> Repo.all()
  end

  defp toggle_active_config(socket, previous_config) do
    request = %{
      channel_config_id: previous_config.id,
      provider: previous_config.provider,
      kind: previous_config.kind
    }

    case connector_command(socket, :connector_lifecycle, %{operation: :context, request: request}) do
      {:ok, %{archived?: false} = descriptor} ->
        set_connector_enabled(
          socket,
          Map.put(descriptor, :enabled, !previous_config.enabled),
          previous_config.name
        )

      _ ->
        {:noreply, put_flash(socket, :error, "This profile changed. Refresh and confirm again.")}
    end
  end

  defp set_connector_enabled(socket, request, name) do
    case connector_command(socket, :connector_lifecycle, %{
           operation: :set_enabled,
           request: request
         }) do
      {:ok, %{channel_config_id: id, enabled: enabled, runtime: sync_result}} ->
        socket = refresh_connector_configs(socket)
        config = Enum.find(socket.assigns.configs, &(&1.id == id))

        {:noreply,
         socket
         |> maybe_put_runtime_sync_flash(
           sync_result,
           "#{name} #{if enabled, do: "enabled", else: "disabled"}."
         )
         |> maybe_open_enabled_connection(config, sync_result)}

      {:error, :stale_connector} ->
        {:noreply, put_flash(socket, :error, "This profile changed. Refresh and confirm again.")}

      _ ->
        verb = if request.enabled, do: "enable", else: "disable"

        {:noreply,
         put_flash(socket, :error, "Could not #{verb} this profile. Refresh and try again.")}
    end
  end

  defp enable_authorized?(_socket, %{enabled: true}), do: true

  defp enable_authorized?(socket, config) do
    is_nil(Settings.enable_disabled_reason(config, socket.assigns.current_user))
  end

  defp maybe_open_enabled_connection(
         %{assigns: %{linked_device: true}} = socket,
         %{enabled: true} = config,
         :ok
       ) do
    case request_capability_snapshot(config.provider, %{config_id: config.id}) do
      {:ok, %{resolved: %{connection_ui_on_enable: true}}} ->
        open_linked_device(socket, config, cancel_connection: true)

      _ ->
        socket
    end
  end

  defp maybe_open_enabled_connection(socket, _config, _sync_result), do: socket

  defp prepare_disable_confirmation(socket, config, message) do
    request = %{
      op: :context,
      channel_config_id: config.id,
      provider: socket.assigns.provider,
      kind: to_string(socket.assigns.kind)
    }

    case connector_command(socket, :connector_lifecycle, %{operation: :context, request: request}) do
      {:ok, %{archived?: false} = descriptor} ->
        {:noreply,
         assign(socket, :confirm_disable, %{
           request: descriptor,
           name: config.name,
           message: message
         })}

      _ ->
        {:noreply,
         put_flash(socket, :error, "Cannot disable this profile. Refresh and try again.")}
    end
  end

  defp disable_policy(_socket, %{enabled: false}), do: :proceed

  defp disable_policy(socket, config) do
    case request_capability_snapshot(config.provider, %{config_id: config.id}) do
      {:ok, %{resolved: %{logout_on_disable: true}}} ->
        {:confirm,
         "Disabling #{socket.assigns.provider_label} will log out this profile. You will need to link it again to reconnect."}

      {:ok, _snapshot} ->
        :proceed

      {:error, :unsupported} ->
        :proceed

      _ ->
        {:error, :capabilities_unavailable}
    end
  end

  defp connector_command(socket, action, request) do
    Event.new(request, :engine,
      actor: BOActor.build(socket.assigns.current_user),
      opts: [
        action: action,
        confidential: true,
        connector_lifecycle: true,
        skip_permissions: BOActor.super_admin?(socket.assigns.current_user)
      ]
    )
    |> NodeRouter.dispatch()
    |> Map.get(:response)
  end

  defp refresh_connector_configs(socket) do
    configs = list_configs(socket.assigns.provider)
    selected = selected_config(configs, selected_id(socket))

    socket
    |> assign(:configs, configs)
    |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
    |> assign(:provider_default_agent_value, provider_default_agent_value(selected))
    |> assign(:selected_config_id, selected && selected.id)
    |> schedule_ingress_status_refresh(configs)
  end

  defp first_enabled_config(socket) do
    case selected_config(socket.assigns.configs, selected_id(socket)) do
      %ChannelConfig{enabled: true} = config -> config
      _ -> nil
    end
  end

  defp selected_config(configs, id) when is_integer(id),
    do: Enum.find(configs, &(&1.id == id))

  defp selected_config([config], nil), do: config
  defp selected_config(_, _), do: nil

  defp selected_id(socket) do
    case Map.fetch(socket.assigns, :selected_config_id) do
      {:ok, id} ->
        id

      :error ->
        case socket.assigns.configs do
          [%ChannelConfig{id: id}] -> id
          _ -> nil
        end
    end
  end

  defp load_retrieval_channels(nil), do: []

  defp load_retrieval_channels(%ChannelConfig{} = config) do
    RetChannel.list_by_config(config.id)
  end

  defp provider_default_agent_value(nil), do: ""

  defp provider_default_agent_value(%ChannelConfig{} = config),
    do:
      config
      |> ChannelConfig.get_provider_agent_choice()
      |> AgentRouting.select_value()

  defp provider_rule(%ChannelConfig{} = config, configured_agent_id),
    do: AgentRouting.rule_attrs(%{channel_config_id: config.id}, configured_agent_id)

  defp retrieval_channel_rule(%RetChannel{} = retrieval_channel, configured_agent_id) do
    AgentRouting.rule_attrs(
      %{
        channel_config_id: retrieval_channel.channel_config_id,
        retrieval_channel_id: retrieval_channel.id
      },
      configured_agent_id
    )
  end

  defp upsert_incoming_routing_rule(rule),
    do: dispatch_engine(:upsert_incoming_message_routing_rules, %{rules: [rule]})

  def retrieval_channel_agent_value(%RetChannel{} = retrieval_channel) do
    case IncomingMessageRouting.get_rule(%{
           channel_config_id: retrieval_channel.channel_config_id,
           retrieval_channel_id: retrieval_channel.id
         }) do
      %{routing_mode: :none} ->
        AgentRouting.none_value()

      %{routing_mode: :agent, configured_agent_id: configured_agent_id} ->
        AgentRouting.select_value(configured_agent_id)

      _ ->
        ""
    end
  end

  defp fetch_and_assign_channels(socket, cfg, team_id) do
    case mattermost_api().list_accessible_channels(cfg, team_id) do
      {:ok, channels} ->
        existing_ids =
          socket.assigns.retrieval_channels
          |> Enum.map(& &1.channel_id)
          |> MapSet.new()

        available =
          channels
          |> Enum.reject(fn ch -> MapSet.member?(existing_ids, ch.id) end)
          |> Enum.map(&normalize_available_channel(&1, cfg))

        socket
        |> assign(:available_channels, available)
        |> assign(:channels_status, :ok)

      {:error, reason} ->
        socket
        |> assign(:available_channels, [])
        |> assign(:channels_status, {:error, reason})
    end
  end

  defp insert_retrieval_channel(socket, cfg, attrs, ch_id, ch_name) do
    case %RetChannel{} |> RetChannel.changeset(attrs) |> Repo.insert() do
      {:ok, _rc} ->
        sync_result = sync_provider_runtime(cfg)

        available =
          Enum.reject(socket.assigns.available_channels, fn ch -> ch.id == ch_id end)

        socket
        |> assign(:retrieval_channels, load_retrieval_channels(cfg))
        |> assign(:available_channels, available)
        |> maybe_put_runtime_sync_flash(sync_result, "#{ch_name} added as retrieval channel.")

      {:error, changeset} ->
        errors = format_errors(changeset) |> Enum.join(", ")
        put_flash(socket, :error, "Failed to add channel: #{errors}")
    end
  end

  defp normalize_available_channel(channel, cfg) do
    type = channel_value(channel, :type)

    channel
    |> Map.put(:channel_kind, channel_kind(type))
    |> Map.put(:display_label, channel_display_label(channel, cfg, type))
  end

  defp channel_kind("P"), do: :private
  defp channel_kind("D"), do: :dm
  defp channel_kind("G"), do: :group_dm
  defp channel_kind("O"), do: :public
  defp channel_kind(_type), do: :channel

  defp channel_display_label(channel, cfg, "D") do
    with other_user_id when is_binary(other_user_id) <- dm_other_user_id(channel, cfg),
         {:ok, user} <- mattermost_api().fetch_user(cfg, other_user_id),
         label when is_binary(label) <- mattermost_user_label(user) do
      "Direct message with #{label}"
    else
      _ -> channel_display_fallback(channel, "Direct message")
    end
  end

  defp channel_display_label(channel, _cfg, "G") do
    channel_display_fallback(channel, "Group message")
  end

  defp channel_display_label(channel, _cfg, _type) do
    channel_display_fallback(channel, "Channel")
  end

  defp dm_other_user_id(channel, cfg) do
    bot_user_id = jido_chat_bot_user_id(cfg)
    name = channel_value(channel, :name)

    if is_binary(bot_user_id) and is_binary(name) do
      name
      |> String.split("__", parts: 2)
      |> Enum.reject(&(&1 == bot_user_id))
      |> List.first()
    end
  end

  defp mattermost_user_label(user) do
    display_name = user |> channel_value(:display_name) |> blank_to_nil()
    full_name = user |> channel_value(:full_name) |> blank_to_nil()
    first_last_name = mattermost_first_last_name(user)
    username = user |> channel_value(:username) |> blank_to_nil()

    display_name || full_name || first_last_name || username
  end

  defp mattermost_first_last_name(user) do
    first_name = user |> channel_value(:first_name) |> blank_to_nil()
    last_name = user |> channel_value(:last_name) |> blank_to_nil()

    [first_name, last_name]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> blank_to_nil()
  end

  defp channel_display_fallback(channel, prefix) do
    display_name = channel |> channel_value(:display_name) |> blank_to_nil()
    name = channel |> channel_value(:name) |> blank_to_nil()
    id = channel_value(channel, :id)

    display_name || name || "#{prefix} #{id}"
  end

  defp channel_value(channel, key) when is_map(channel) do
    Map.get(channel, key) || Map.get(channel, Atom.to_string(key))
  end

  defp blank_to_nil(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  defp format_errors(%Ecto.Changeset{} = changeset) do
    ChangesetErrors.format(changeset,
      join: false,
      humanize_fields: true,
      field_separator: " "
    )
  end

  defp mattermost_api do
    RuntimeDeps.mattermost_api()
  end

  defp http_client do
    RuntimeDeps.http_client()
  end

  defp deliver_outgoing(provider, channel_id, message) do
    provider_atom =
      case provider do
        p when is_atom(p) ->
          p

        p when is_binary(p) ->
          case Bridge.provider_to_bridge_key(p) do
            nil ->
              Logger.warning(
                "[ChannelsLive] Unsupported provider string #{inspect(p)} for deliver_outgoing"
              )

              nil

            key ->
              key
          end

        _other ->
          Logger.warning(
            "[ChannelsLive] Unexpected provider type #{inspect(provider)} for deliver_outgoing"
          )

          nil
      end

    if is_nil(provider_atom) do
      {:error, {:unsupported_provider, provider}}
    else
      outgoing = %Zaq.Engine.Messages.Outgoing{
        body: message,
        channel_id: channel_id,
        provider: provider_atom
      }

      event =
        Zaq.Event.new(outgoing, :channels, opts: [action: :deliver_outgoing])

      Zaq.NodeRouter.dispatch(event).response
    end
  end

  defp decode_posts_body(body) when is_map(body), do: body

  defp decode_posts_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> %{"order" => [], "posts" => %{}}
    end
  end

  defp decode_posts_body(_), do: %{"order" => [], "posts" => %{}}

  defp maybe_put_runtime_sync_flash(socket, :ok, success_message) do
    put_flash(socket, :info, success_message)
  end

  defp maybe_put_runtime_sync_flash(socket, {:error, :invalid_response}, success_message),
    do: maybe_put_runtime_sync_flash(socket, :invalid_response, success_message)

  defp maybe_put_runtime_sync_flash(socket, {:error, reason}, success_message) do
    socket
    |> put_flash(:info, success_message)
    |> put_flash(:error, "Runtime sync failed: #{inspect(reason)}")
  end

  defp maybe_put_runtime_sync_flash(socket, other, success_message) do
    socket
    |> put_flash(:info, success_message)
    |> put_flash(:error, "Runtime sync returned unexpected result: #{inspect(other)}")
  end

  defp with_visible_token(changeset, raw_token \\ nil)

  defp with_visible_token(%Ecto.Changeset{} = changeset, raw_token) when is_binary(raw_token) do
    Ecto.Changeset.put_change(changeset, :token, raw_token)
  end

  defp with_visible_token(%Ecto.Changeset{} = changeset, _raw_token) do
    case changeset.data do
      %ChannelConfig{token: token} when is_binary(token) and token != "" ->
        Ecto.Changeset.put_change(changeset, :token, token)

      _ ->
        changeset
    end
  end

  defp sync_provider_runtime(nil), do: :ok

  defp sync_provider_runtime(%ChannelConfig{provider: provider}) do
    event = Event.new(%{provider: provider}, :channels, opts: [action: :sync_provider_runtime])
    NodeRouter.dispatch(event).response
  end

  defp sync_channel_runtime(before_config, after_config) do
    action =
      if after_config.kind == "data_source",
        do: :sync_data_source_runtime,
        else: :sync_channel_runtime

    event =
      Event.new(
        %{
          before_config: ChannelConfig.to_runtime_config(before_config),
          after_config: ChannelConfig.to_runtime_config(after_config)
        },
        :channels,
        opts: [action: action, confidential: true]
      )

    NodeRouter.dispatch(event).response
  end

  defp put_archive_result_flash(socket, result, message) do
    case result.ingress do
      {:warning, reason} ->
        put_flash(
          socket,
          :info,
          "#{message} Webhook ingress subscription was not deleted (#{inspect(reason)})."
        )

      _ ->
        put_flash(socket, :info, message)
    end
  end

  defp delete_config_success_socket(socket) do
    configs = list_configs(socket.assigns.provider)
    first_config = selected_config(configs, selected_id(socket))

    socket
    |> assign(:confirm_delete, nil)
    |> assign(:configs, configs)
    |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
    |> assign(:provider_default_agent_value, provider_default_agent_value(first_config))
    |> assign(:selected_config_id, first_config && first_config.id)
    |> assign(:retrieval_channels, load_retrieval_channels(first_config))
    |> schedule_ingress_status_refresh(configs)
  end

  defp connector_provider_label(config, label) do
    account = Settings.nested(config, "account")

    case account["external_id"] || account[:external_id] do
      id when is_binary(id) and id != "" -> "#{label} - #{id}"
      _ -> label
    end
  end

  defp test_connection(%ChannelConfig{} = config, channel_id) when is_binary(channel_id) do
    event =
      Event.new(
        %{config: config, channel_id: channel_id},
        :channels,
        opts: [action: :test_connection]
      )

    NodeRouter.dispatch(event).response
  end

  defp configuration_save_error(socket, %Ecto.Changeset{} = changeset, raw_token) do
    changeset = with_visible_token(changeset, raw_token)

    socket
    |> assign(:changeset, changeset)
    |> assign(:form, to_form(changeset, as: :form))
    |> assign(:modal_errors, format_errors(changeset))
  end

  defp configuration_save_error(socket, {:validation, errors}, _token),
    do: assign(socket, :live_update_errors, errors)

  defp configuration_save_error(socket, {:configuration, errors}, _token) do
    assign(
      socket,
      :modal_errors,
      Enum.flat_map(errors, fn {key, messages} -> Enum.map(messages, &"#{key}: #{&1}") end)
    )
  end

  defp configuration_save_error(socket, _reason, _token) do
    assign(socket, :modal_errors, [
      "Unable to save configuration. It may have changed since this editor was opened. Reload and try again."
    ])
  end

  defp load_live_updates(socket, config) do
    socket =
      assign(socket,
        live_update_policy: nil,
        live_update_errors: %{},
        live_update_load_error: nil,
        live_update_revision: nil
      )

    if socket.assigns.kind == :retrieval do
      case dispatch_live_update_settings(socket, %{op: :snapshot, id: config.id}) do
        {:ok, %{policy: policy, revision: revision}} ->
          assign(socket, live_update_policy: policy, live_update_revision: revision)

        _ ->
          assign(socket, :live_update_load_error, "Unable to load streamed-update settings")
      end
    else
      socket
    end
  end

  defp update_live_update_draft(socket, event) do
    if socket.assigns.modal == :edit and socket.assigns.kind == :retrieval do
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

  defp persist_modal_configuration(socket, params) do
    validate = fn changeset, provider ->
      changeset
      |> maybe_validate_connect_credential_provider(provider)
      |> maybe_validate_global_base_url_requirement(socket.assigns.kind, provider)
    end

    if socket.assigns.modal == :edit and socket.assigns.kind == :retrieval do
      changeset =
        ChannelConfigPersistence.changeset(
          socket.assigns.modal,
          socket.assigns.changeset.data,
          params,
          config_changeset_options(socket.assigns.changeset.data, params)
        )
        |> validate.(socket.assigns.provider)

      if changeset.valid?,
        do: persist_grouped_configuration(socket, params),
        else: {:error, changeset}
    else
      ChannelConfigPersistence.persist(
        socket.assigns.modal,
        socket.assigns.changeset.data,
        params,
        socket.assigns.provider,
        validate,
        config_changeset_options(socket.assigns.changeset.data, params)
      )
    end
  end

  defp persist_grouped_configuration(socket, params) do
    request = %{
      op: :save_configuration,
      id: socket.assigns.changeset.data.id,
      revision: socket.assigns.live_update_revision,
      params: params,
      policy: socket.assigns.live_update_policy,
      adapter_authentication:
        config_changeset_options(socket.assigns.changeset.data, params)[:adapter_authentication] ==
          true
    }

    with {:ok, %{id: id}} <- dispatch_live_update_settings(socket, request),
         do: {:ok, Repo.get!(ChannelConfig, id)}
  end

  defp dispatch_live_update_settings(socket, request) do
    request
    |> Event.new(:engine,
      actor: BOActor.build(socket.assigns.current_user),
      opts: [action: :manage_live_update_settings, confidential: true]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp dispatch_engine(action, request \\ %{}) do
    EngineDispatch.dispatch(action, request)
  end

  defp engine_connect_fetch_credential(id),
    do: dispatch_engine(:connect_fetch_credential, %{credential_id: id})

  defp engine_connect_list_credentials,
    do: dispatch_engine(:connect_list_credentials)

  defp engine_connect_list_grants(filters) when is_map(filters),
    do: dispatch_engine(:connect_list_grants, %{filters: filters})

  defp engine_connect_change_credential(credential, attrs),
    do: dispatch_engine(:connect_change_credential, %{credential: credential, attrs: attrs})

  defp engine_connect_create_credential(attrs),
    do: dispatch_engine(:connect_create_credential, %{attrs: attrs})

  def jido_chat_bot_name(%ChannelConfig{} = config) do
    config.settings
    |> Map.get("jido_chat", %{})
    |> Map.get("bot_name")
  end

  def jido_chat_bot_user_id(%ChannelConfig{} = config) do
    config.settings
    |> Map.get("jido_chat", %{})
    |> Map.get("bot_user_id")
  end

  def jido_chat_bot_name_from_changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_field(:settings, %{})
    |> Map.get("jido_chat", %{})
    |> Map.get("bot_name", "")
  end

  def jido_chat_bot_user_id_from_changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_field(:settings, %{})
    |> Map.get("jido_chat", %{})
    |> Map.get("bot_user_id", "")
  end

  def connect_credential_id_from_changeset(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_field(:settings, %{})
    |> Map.get("connect", %{})
    |> Map.get("credential_id", "")
  end

  def oauth_claim_url_for_changeset(%Ecto.Changeset{} = changeset) do
    oauth_claim_state_for_changeset(changeset).url
  end

  def oauth_claim_state_for_changeset(%Ecto.Changeset{} = changeset) do
    OAuthClaimState.for_changeset(changeset)
  end

  def oauth_claim_state_for_changeset(_), do: OAuthClaimState.for_changeset(nil)

  def active_grant_for_config(config, grants_by_config) do
    Map.get(grants_by_config || %{}, config.id)
  end

  def credential_auth_kind_from_changeset(%Ecto.Changeset{} = changeset) do
    Ecto.Changeset.get_field(changeset, :auth_kind, "oauth2")
  end

  def credential_auth_kind_from_changeset(_), do: "oauth2"

  defp connect_credentials_for(:data_source, provider) do
    expected_provider = credential_provider_for(provider)

    engine_connect_list_credentials()
    |> Enum.filter(&(&1.provider == expected_provider))
  end

  defp connect_credentials_for(_, _), do: []

  defp grants_by_config(:data_source, configs) do
    config_ids = Enum.map(configs, &to_string(&1.id))

    engine_connect_list_grants(%{resource_type: "data_source", status: "active"})
    |> Enum.filter(&(&1.resource_id in config_ids))
    |> Enum.group_by(&String.to_integer(&1.resource_id))
    |> Map.new(fn {config_id, grants} ->
      latest = Enum.max_by(grants, & &1.id)
      {config_id, latest}
    end)
  end

  defp grants_by_config(_, _configs), do: %{}

  defp credential_params_for_create(params, socket) do
    params
    |> Map.put("provider", credential_provider_for(socket.assigns.provider))
    |> Map.put("request_format", "bearer")
    |> Map.put_new("user_level", false)
    |> Map.put_new("metadata", %{})
  end

  defp put_connect_credential_id(settings, credential_id) when is_map(settings) do
    connect =
      settings
      |> Map.get("connect", %{})
      |> Map.put("credential_id", to_string(credential_id))

    Map.put(settings, "connect", connect)
  end

  defp credential_provider_for(provider), do: provider

  defp maybe_validate_connect_credential_provider(changeset, provider) do
    settings = Ecto.Changeset.get_field(changeset, :settings, %{})

    credential_id =
      settings
      |> Map.get("connect", %{})
      |> Map.get("credential_id")

    expected_provider = credential_provider_for(provider)

    case credential_id do
      id when id in [nil, ""] ->
        changeset

      id ->
        case engine_connect_fetch_credential(id) do
          {:ok, credential} when credential.provider == expected_provider ->
            changeset

          {:ok, _credential} ->
            Ecto.Changeset.add_error(
              changeset,
              :settings,
              "selected credential provider does not match this data source"
            )

          {:error, :not_found} ->
            Ecto.Changeset.add_error(changeset, :settings, "selected credential was not found")
        end
    end
  end

  defp maybe_validate_global_base_url_requirement(changeset, kind, provider) do
    if provider_requires_global_base_url?(kind, provider) and
         is_nil(Zaq.System.get_global_base_url()) do
      Ecto.Changeset.add_error(
        changeset,
        :settings,
        "Global base URL is required for webhook/watch capable providers. Configure it in System Configuration > Global."
      )
    else
      changeset
    end
  end

  defp provider_requires_global_base_url?(:data_source, provider) do
    case Bridge.capability_snapshot(provider) do
      {:ok, %{resolved: resolved}} when is_map(resolved) ->
        Bridge.webhook_capability_declared?(resolved)

      _ ->
        false
    end
  end

  defp provider_requires_global_base_url?(_kind, provider) do
    Application.get_env(:zaq, :channels, %{})
    |> Enum.find_value(false, fn {key, cfg} ->
      if to_string(key) == to_string(provider) do
        Map.get(cfg, :ingress_mode) == :webhook
      else
        false
      end
    end)
  end

  defp ensure_global_base_url_for_oauth2("oauth2") do
    if is_nil(Zaq.System.get_global_base_url()) do
      {:error,
       "Global base URL is required before creating an OAuth2 credential. Configure it in Global settings."}
    else
      :ok
    end
  end

  defp ensure_global_base_url_for_oauth2(_), do: :ok

  defp load_capabilities(socket) do
    event =
      Event.new(%{provider: socket.assigns.provider, scope: :provider}, :channels,
        opts: [action: :channel_capability_snapshot]
      )

    case NodeRouter.dispatch(event).response do
      {:ok, snapshot} when is_map(snapshot) ->
        assign(socket,
          capabilities_snapshot: snapshot,
          capabilities_error: false,
          linked_device: linked_device_capability?(snapshot)
        )

      _ ->
        assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
    end
  rescue
    _error -> assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
  catch
    _kind, _reason -> assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
  end

  defp linked_device_capability?(capabilities) do
    get_in(capabilities, [:resolved, :authentication_flow]) == :linked_device or
      get_in(capabilities, [:resolved, :connection_ui_on_enable]) == true
  end

  defp request_capability_snapshot(provider, params) do
    event =
      Event.new(Map.put(params, :provider, provider), :channels,
        opts: [action: :channel_capability_snapshot]
      )

    NodeRouter.dispatch(event).response
  end

  defp ingress_statuses(configs, actor) when is_list(configs) do
    configs
    |> IngressStatusUI.collect(&ingress_status(&1, actor))
    |> Map.new(fn %{id: id, status: status} -> {id, status} end)
  end

  defp ingress_status_loading(configs) when is_list(configs) do
    Map.new(configs, fn config -> {config.id, true} end)
  end

  attr :id, :string, required: true
  attr :name, :string, required: true

  defp whatsapp_storage_fields(assigns) do
    assigns = assign(assigns, :storage_mode, Settings.defaults(:whatsapp)["storage_mode"])

    ~H"""
    <fieldset id={@id} class="zaq-layout-stack">
      <legend class="zaq-field-label-uppercase zaq-text-caption">Session storage</legend>
      <input type="hidden" name={@name} value={@storage_mode} />
      <div class="zaq-layout-inline">
        <strong class="zaq-text-body" style="color: var(--zaq-text-color-body-default)">RAM</strong>
        <ZaqWeb.Components.DesignSystem.Switch.switch
          id={@id <> "-switch"}
          mode={:enum}
          value={@storage_mode}
          off_value={@storage_mode}
          on_value="persistent"
          off_label="Database storage"
          form_hidden={false}
          disabled
        />
        <span class="zaq-text-body" style="color: var(--zaq-text-color-body-tertiary)">
          Database <span class="zaq-text-body-sm">(Coming soon)</span>
        </span>
      </div>
      <ZaqWeb.Components.DesignSystem.FeedbackBanner.feedback_banner
        id={@id <> "-warning"}
        kind={:warning}
        message="Restarting ZAQ or Mnesia clears RAM sessions, sender keys, device lists and identity mappings. Message delivery or decryption may be affected until this state is rebuilt. Your linked account credentials remain in encrypted storage."
        note
        show_icon={false}
        auto_dismiss={false}
        dismissible={false}
      />
    </fieldset>
    """
  end

  defp open_linked_device(socket, config, opts \\ []) do
    provider = socket.assigns.provider
    actor = BOActor.build(socket.assigns.current_user)
    owner = self()
    id = config && config.id

    dispatch =
      if id,
        do: &saved_device_command(provider, id, actor, &1),
        else: &pairing_command(provider, actor, &1)

    params = if id, do: %{}, else: %{owner: owner}

    socket
    |> close_linked_device()
    |> assign(:linked_device_modal, %{
      config_id: id,
      name:
        if(config, do: config.name, else: "Link your #{socket.assigns.provider_label} account"),
      cancel_connection: Keyword.get(opts, :cancel_connection, false)
    })
    |> DeviceSignInPolling.open(%{ref: nil, status: "pending", observe: false},
      view_key: :linked_device_status,
      dispatch: dispatch,
      begin_params: params,
      max_observations: 90,
      on_complete: &linked_device_saved/2,
      failure_summary: "Device connection could not be checked or restarted"
    )
    |> DeviceSignInPolling.request(
      if(id, do: {:observe, {:connector, id}}, else: {:begin, params})
    )
  end

  defp close_linked_device(socket),
    do: socket |> DeviceSignInPolling.dismiss() |> assign(:linked_device_modal, nil)

  defp pairing_command(provider, actor, command),
    do: device_event(provider, actor, :pair_linked_device, %{command: command})

  defp saved_device_command(provider, id, actor, {:begin, _}) do
    case device_event(provider, actor, :sync_provider_runtime, %{channel_config_id: id}) do
      :ok -> saved_device_command(provider, id, actor, {:observe, {:connector, id}})
      error -> error
    end
  end

  defp saved_device_command(provider, id, actor, {:observe, _}),
    do:
      device_event(provider, actor, :channel_ingress_status, %{
        channel_config_id: id,
        sign_in: true
      })

  defp device_event(provider, actor, action, request) do
    Event.new(Map.put(request, :provider, provider), :channels,
      actor: actor,
      opts: [
        action: action,
        confidential: true,
        skip_permissions: actor[:skip_permissions] == true
      ]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp linked_device_saved(socket, saved) do
    configs = list_configs(socket.assigns.provider)
    config = Enum.find(configs, &(&1.id == saved.id))

    socket
    |> close_linked_device()
    |> assign(:configs, configs)
    |> assign(:selected_config_id, saved.id)
    |> assign(:retrieval_channels, load_retrieval_channels(config))
    |> assign(:grants_by_config, grants_by_config(socket.assigns.kind, configs))
    |> schedule_ingress_status_refresh(configs)
    |> put_flash(
      :info,
      if(saved.runtime_pending,
        do: "Account saved. Connection is pending; retry from the channel.",
        else: "Account connected."
      )
    )
  end

  defp schedule_ingress_status_refresh(socket, configs) when is_list(configs) do
    actor = BOActor.build(socket.assigns[:current_user])

    socket
    |> close_linked_device()
    |> assign(:ingress_statuses, %{})
    |> assign(:ingress_status_loading, ingress_status_loading(configs))
    |> assign(:ingress_status_refresh_attempts, 0)
    |> start_async(:ingress_statuses, fn -> ingress_statuses(configs, actor) end)
  end

  defp retry_ingress_status_refresh(socket) do
    configs = socket.assigns.configs
    actor = BOActor.build(socket.assigns[:current_user])
    start_async(socket, :ingress_statuses, fn -> ingress_statuses(configs, actor) end)
  end

  defp maybe_schedule_pending_ingress_status_refresh(socket) do
    IngressStatusUI.maybe_schedule_pending_refresh(
      socket,
      :refresh_pending_ingress_statuses,
      @pending_ingress_status_retry_ms,
      @pending_ingress_status_max_attempts
    )
  end

  defp ingress_status(%ChannelConfig{} = config, actor) do
    runtime_config =
      config
      |> ChannelConfig.to_runtime_config()

    event =
      Event.new(%{provider: config.provider, config: runtime_config}, :channels,
        actor: actor,
        opts: [
          action: :channel_ingress_status,
          confidential: true,
          skip_permissions: actor[:skip_permissions] == true
        ]
      )

    event
    |> NodeRouter.dispatch()
    |> Map.get(:response)
    |> IngressStatusUI.normalize_response()
    |> Map.drop([:qr])
  end

  defp open_credential_modal(socket, changeset, :ok) do
    socket
    |> assign(:credential_modal, true)
    |> assign(:credential_changeset, changeset)
    |> assign(:credential_form, to_form(changeset, as: :credential))
    |> assign(:credential_errors, [])
  end

  defp open_credential_modal(socket, changeset, {:error, message}) do
    socket
    |> assign(:credential_modal, true)
    |> assign(:credential_changeset, changeset)
    |> assign(:credential_form, to_form(changeset, as: :credential))
    |> assign(:credential_errors, [message])
  end
end
