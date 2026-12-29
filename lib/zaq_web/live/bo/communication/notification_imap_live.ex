defmodule ZaqWeb.Live.BO.Communication.NotificationImapLive do
  use ZaqWeb, :live_view
  on_mount {ZaqWeb.Live.BO.Communication.ServiceGate, [:channels]}

  import Zaq.Helpers, only: [blank?: 1]

  require Logger

  alias Zaq.Channels.EmailBridge.ImapConfigHelpers
  alias Zaq.Engine.ChannelConfig
  alias Zaq.NodeRouter
  alias Zaq.System.ImapConfig
  alias Zaq.Types.EncryptedString
  alias ZaqWeb.ChangesetErrors
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.Communication.EmailConnectorSelection, as: ConnectorSelection

  @imap_provider "email:imap"

  @impl true
  def mount(_params, _session, socket) do
    {:ok, snapshot} = email_settings(socket, :snapshot, %{provider: @imap_provider})
    socket = ConnectorSelection.initialize(socket, snapshot)
    config = current_imap_config(socket)
    channel = selected_channel(socket)
    changeset = ImapConfig.changeset(config, %{})

    {:ok,
     socket
     |> assign(:current_path, "/bo/channels/retrieval/email/imap")
     |> assign(:page_title, "IMAP Configuration")
     |> load_capabilities()
     |> assign(:capability_modal_open, false)
     |> assign(:form, to_form(changeset))
     |> assign(:imap_enabled, config.enabled)
     |> assign(:smtp_configs, snapshot.smtp_configs)
     |> assign(:smtp_reply_config_id, imap_smtp_config_id(channel))
     |> assign(:mailbox_assignment_targets, selected_mailboxes(config.selected_mailboxes))
     |> assign(:available_mailboxes, mailbox_options(config.selected_mailboxes, []))
     |> assign(:mailbox_status, :idle)
     |> assign(:save_status, :idle)}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, assign(socket, :current_path, "/bo/channels/retrieval/email/imap")}
  end

  @impl true
  def handle_event("open_capabilities", _params, socket) do
    socket = if socket.assigns[:capabilities_error], do: load_capabilities(socket), else: socket
    {:noreply, assign(socket, :capability_modal_open, true)}
  end

  def handle_event("close_capabilities", _params, socket) do
    {:noreply, assign(socket, :capability_modal_open, false)}
  end

  def handle_event("new_connector", _params, socket) do
    socket = socket |> assign(:selected_config_id, :new) |> assign(:available_mailboxes, [])
    config = current_imap_config(socket)

    {:noreply,
     socket
     |> assign_persisted_imap_state(
       config,
       selected_channel(socket),
       ImapConfig.changeset(config, %{})
     )
     |> assign(:mailbox_status, :idle)
     |> assign(:save_status, :idle)}
  end

  @impl true
  def handle_event("select_connector", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.configs, &(to_string(&1.id) == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Connector not found.")}

      selected ->
        socket = assign(socket, :selected_config_id, selected.id)
        config = current_imap_config(socket)
        channel = selected_channel(socket)
        changeset = ImapConfig.changeset(config, %{})

        {:noreply,
         socket
         |> assign_persisted_imap_state(config, channel, changeset)
         |> assign(:mailbox_status, :idle)
         |> assign(:save_status, :idle)}
    end
  end

  @impl true
  def handle_event("validate", %{"imap_config" => params}, socket) do
    config = current_imap_config(socket)

    changeset =
      config
      |> ImapConfig.changeset(params)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:form, to_form(changeset))
     |> assign(
       :smtp_reply_config_id,
       Map.get(params, "smtp_config_id", socket.assigns.smtp_reply_config_id)
     )
     |> assign(
       :available_mailboxes,
       mailbox_options(
         Ecto.Changeset.get_field(changeset, :selected_mailboxes, []),
         socket.assigns.available_mailboxes
       )
     )
     |> assign(:save_status, :idle)}
  end

  @impl true
  def handle_event("load_mailboxes", _params, socket) do
    config = config_from_changeset(socket.assigns.form.source)

    case validate_mailbox_load_inputs(config) do
      :ok ->
        selected = Ecto.Changeset.get_field(socket.assigns.form.source, :selected_mailboxes, [])
        spawn_mailbox_loader(mailbox_load_params(config), selected)

        {:noreply,
         socket
         |> assign(:mailbox_status, :loading)}

      {:error, message} ->
        {:noreply,
         socket
         |> assign(:mailbox_status, {:error, message})}
    end
  end

  @impl true
  def handle_event("save", %{"imap_config" => params}, socket) do
    config = current_imap_config(socket)
    params = Map.drop(params, ["provider_default_agent_id", "mailbox_agent_ids"])
    changeset = ImapConfig.changeset(config, params)

    case save_imap_settings(socket, changeset) do
      {:ok, result} ->
        socket = ConnectorSelection.refresh(socket, result.snapshot)

        fresh = current_imap_config(socket)
        channel = selected_channel(socket)
        fresh_changeset = ImapConfig.changeset(fresh, %{})

        {:noreply,
         socket
         |> assign(:smtp_configs, result.snapshot.smtp_configs)
         |> assign_persisted_imap_state(fresh, channel, fresh_changeset)
         |> assign(:save_status, :ok)
         |> maybe_put_runtime_pending(result.runtime)}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply,
         socket
         |> assign(:form, to_form(Map.put(cs, :action, :validate)))
         |> assign(:save_status, {:error, format_changeset_errors(cs)})}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Failed to save IMAP configuration.")
         |> assign(:save_status, {:error, inspect(reason)})}
    end
  end

  @impl true
  def handle_event("activate", _params, socket) do
    config = current_imap_config(socket)
    changeset = ImapConfig.changeset(config, %{"enabled" => to_string(!config.enabled)})

    case save_imap_settings(socket, changeset) do
      {:ok, result} ->
        socket = ConnectorSelection.refresh(socket, result.snapshot)

        fresh = current_imap_config(socket)
        channel = selected_channel(socket)
        fresh_changeset = ImapConfig.changeset(fresh, %{})

        {:noreply,
         socket
         |> assign_persisted_imap_state(fresh, channel, fresh_changeset)
         |> assign(:save_status, :idle)
         |> maybe_put_runtime_pending(result.runtime)}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply,
         socket
         |> assign(:save_status, {:error, format_changeset_errors(cs)})}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Failed to update IMAP status.")
         |> assign(:save_status, {:error, inspect(reason)})}
    end
  end

  @impl true
  def handle_info({:load_mailboxes_result, config, selected, result}, socket) do
    case result do
      {:ok, mailboxes} ->
        {:noreply,
         socket
         |> assign(:available_mailboxes, mailbox_options(selected, mailboxes))
         |> assign(:mailbox_status, :ok)}

      {:error, reason} ->
        message = format_load_error(reason)

        Logger.error(
          "[NotificationImapLive] mailbox load failed provider=#{@imap_provider} url=#{inspect(ImapConfigHelpers.get(config, :url))} ssl=#{inspect(ImapConfigHelpers.get(config, :ssl))} port=#{inspect(ImapConfigHelpers.get(config, :port))} username=#{inspect(ImapConfigHelpers.get(config, :username))} reason=#{inspect(reason)}"
        )

        {:noreply,
         socket
         |> assign(:mailbox_status, {:error, message})}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp format_changeset_errors(changeset) do
    ChangesetErrors.format(changeset, field_separator: " ")
  end

  defp selected_channel(socket),
    do: ConnectorSelection.selected_channel(socket, @imap_provider)

  defp current_imap_config(socket) do
    channel = selected_channel(socket)
    settings = if channel, do: ChannelConfig.imap_settings(channel), else: %{}

    %ImapConfig{
      enabled: if(channel, do: channel.enabled, else: false),
      url: if(channel, do: channel.url, else: nil),
      port: parse_int(ImapConfigHelpers.get(settings, "port"), 993),
      ssl: ImapConfigHelpers.get(settings, "ssl") != false,
      username: ImapConfigHelpers.get(settings, "username"),
      password: decrypt_token(channel),
      selected_mailboxes: selected_mailboxes_string(settings),
      mark_as_read: ImapConfigHelpers.get(settings, "mark_as_read") != false,
      load_initial_unread: ImapConfigHelpers.get(settings, "load_initial_unread") == true,
      ssl_depth: parse_int(ImapConfigHelpers.get(settings, "ssl_depth"), 3),
      poll_interval: parse_int(ImapConfigHelpers.get(settings, "poll_interval"), 30_000),
      idle_timeout: parse_int(ImapConfigHelpers.get(settings, "idle_timeout"), 1_500_000)
    }
  end

  defp save_imap_settings(_socket, %Ecto.Changeset{valid?: false} = changeset),
    do: {:error, changeset}

  defp save_imap_settings(socket, %Ecto.Changeset{valid?: true} = changeset) do
    email_settings(socket, :save, %{
      provider: @imap_provider,
      selected_config_id: socket.assigns.selected_config_id,
      params: changeset.params || %{}
    })
  end

  defp imap_smtp_config_id(nil), do: nil

  defp imap_smtp_config_id(channel),
    do: get_in(channel.settings || %{}, ["imap", "smtp_config_id"])

  defp selected_mailboxes(value), do: ImapConfig.normalize_mailboxes(value)

  defp selected_mailboxes_string(settings) do
    settings
    |> ImapConfigHelpers.get("selected_mailboxes")
    |> case do
      list when is_list(list) -> list
      _ -> ["INBOX"]
    end
  end

  defp config_from_changeset(changeset) do
    %ImapConfig{
      enabled: Ecto.Changeset.get_field(changeset, :enabled, false),
      url: Ecto.Changeset.get_field(changeset, :url),
      port: Ecto.Changeset.get_field(changeset, :port, 993),
      ssl: Ecto.Changeset.get_field(changeset, :ssl, true),
      username: Ecto.Changeset.get_field(changeset, :username),
      password: Ecto.Changeset.get_field(changeset, :password),
      selected_mailboxes: Ecto.Changeset.get_field(changeset, :selected_mailboxes, ["INBOX"]),
      mark_as_read: Ecto.Changeset.get_field(changeset, :mark_as_read, true),
      load_initial_unread: Ecto.Changeset.get_field(changeset, :load_initial_unread, false),
      ssl_depth: Ecto.Changeset.get_field(changeset, :ssl_depth, 3),
      poll_interval: Ecto.Changeset.get_field(changeset, :poll_interval, 30_000),
      idle_timeout: Ecto.Changeset.get_field(changeset, :idle_timeout, 1_500_000)
    }
  end

  defp mailbox_load_params(%ImapConfig{} = config) do
    %{
      provider: @imap_provider,
      url: config.url,
      token: config.password,
      settings: %{
        "imap" => %{
          "port" => config.port,
          "ssl" => config.ssl,
          "ssl_depth" => config.ssl_depth,
          "username" => config.username,
          "selected_mailboxes" => ImapConfig.normalize_mailboxes(config.selected_mailboxes),
          "mark_as_read" => config.mark_as_read,
          "load_initial_unread" => config.load_initial_unread,
          "poll_interval" => config.poll_interval,
          "idle_timeout" => config.idle_timeout
        }
      }
    }
  end

  defp spawn_mailbox_loader(config, selected) do
    caller = self()

    Task.start(fn ->
      result =
        try do
          list_mailboxes(config)
        rescue
          error -> {:error, {:mailbox_load_failed, Exception.message(error)}}
        catch
          :exit, reason -> {:error, {:mailbox_load_failed, reason}}
        end

      send(caller, {:load_mailboxes_result, config, selected, result})
    end)
  end

  defp load_capabilities(socket) do
    event =
      Zaq.Event.new(%{provider: @imap_provider, scope: :provider}, :channels,
        opts: [action: :channel_capability_snapshot]
      )

    case NodeRouter.dispatch(event).response do
      {:ok, snapshot} when is_map(snapshot) ->
        assign(socket, capabilities_snapshot: snapshot, capabilities_error: false)

      _ ->
        assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
    end
  rescue
    _error -> assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
  catch
    _kind, _reason -> assign(socket, capabilities_snapshot: %{}, capabilities_error: true)
  end

  defp email_settings(socket, op, request) do
    opts = [action: :email_connector_settings, confidential: true]

    opts =
      if channels_module() == Zaq.Channels.Api,
        do: opts,
        else: Keyword.put(opts, :runtime_module, channels_module())

    event =
      Zaq.Event.new(Map.put(request, :op, op), :engine,
        actor: BOActor.build(socket.assigns[:current_user]),
        opts: opts
      )

    case node_router_module().dispatch(event) do
      %Zaq.Event{response: response} -> response
      _ -> {:error, :engine_unavailable}
    end
  end

  defp list_mailboxes(config) do
    channels_mod = channels_module()
    node_router_mod = node_router_module()

    request =
      if channels_mod == Zaq.Channels.Api do
        %{provider: @imap_provider, config: config}
      else
        %{module: channels_mod, function: :list_mailboxes, args: [@imap_provider, config]}
      end

    request
    |> Zaq.Event.new(:channels, opts: [action: :list_mailboxes])
    |> node_router_mod.dispatch()
    |> Map.get(:response)
  end

  defp assign_persisted_imap_state(socket, fresh, channel, fresh_changeset) do
    socket
    |> assign(:imap_enabled, fresh.enabled)
    |> assign(:smtp_reply_config_id, imap_smtp_config_id(channel))
    |> assign(:mailbox_assignment_targets, selected_mailboxes(fresh.selected_mailboxes))
    |> assign(:form, to_form(fresh_changeset))
    |> assign(
      :available_mailboxes,
      mailbox_options(fresh.selected_mailboxes, socket.assigns.available_mailboxes)
    )
  end

  defp maybe_put_runtime_pending(socket, :synced), do: socket

  defp maybe_put_runtime_pending(socket, {:pending, reason}) do
    put_flash(
      socket,
      :error,
      "IMAP runtime sync failed: #{inspect(reason)}. Settings were saved."
    )
  end

  defp mailbox_options(selected, available) do
    ImapConfigHelpers.normalize_mailbox_names(List.wrap(selected) ++ List.wrap(available))
  end

  defp validate_mailbox_load_inputs(%ImapConfig{} = cfg) do
    cond do
      blank?(cfg.url) -> {:error, "IMAP URL is required before loading mailboxes."}
      blank?(cfg.username) -> {:error, "IMAP username is required before loading mailboxes."}
      blank?(cfg.password) -> {:error, "IMAP password is required before loading mailboxes."}
      true -> :ok
    end
  end

  defp format_load_error({:list_mailboxes_failed, reason}),
    do: "Unable to load mailboxes from IMAP server. #{format_reason(reason)}"

  defp format_load_error({:connect_failed, reason}),
    do: "Unable to connect to IMAP server. #{format_reason(reason)}"

  defp format_load_error(reason),
    do: "Connection failed while loading IMAP mailboxes. #{format_reason(reason)}"

  defp format_reason(:auth_failed), do: "Authentication failed. Check username/password."
  defp format_reason(:econnrefused), do: "Connection refused. Check URL and port."
  defp format_reason(:timeout), do: "Connection timed out."
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)

  defp decrypt_token(nil), do: nil

  defp decrypt_token(%ChannelConfig{token: token}) do
    case EncryptedString.decrypt(token) do
      {:ok, decrypted} -> decrypted
      {:error, _} -> nil
    end
  end

  defp parse_int(value, _default) when is_integer(value) and value > 0, do: value

  defp parse_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end

  defp parse_int(_value, default), do: default

  defp channels_module,
    do: Application.get_env(:zaq, :notification_imap_router_module, Zaq.Channels.Api)

  defp node_router_module,
    do: Application.get_env(:zaq, :notification_imap_node_router_module, NodeRouter)
end
