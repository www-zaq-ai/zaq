defmodule ZaqWeb.Live.BO.Communication.NotificationSmtpLive do
  use ZaqWeb, :live_view

  import Zaq.Helpers, only: [blank?: 1]
  require Logger

  alias Zaq.ConnectorConfig.FileSettings
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.System.EmailConfig
  alias ZaqWeb.ChangesetErrors
  alias ZaqWeb.Components.ConnectionSettings
  alias ZaqWeb.Components.DesignSystem.Input
  alias ZaqWeb.Components.FileDeliverySettings
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.Communication.CapabilitySnapshot
  alias ZaqWeb.Live.BO.Communication.EmailConnectorSelection, as: ConnectorSelection

  @smtp_provider "email:smtp"

  @impl true
  def mount(_params, _session, socket) do
    {:ok, snapshot} = email_settings(socket, :snapshot, %{provider: @smtp_provider})
    socket = ConnectorSelection.initialize(socket, snapshot)
    config = current_email_config(socket)
    changeset = EmailConfig.changeset(config, %{})

    {:ok,
     socket
     |> assign(:current_path, "/bo/channels/retrieval/email/smtp")
     |> assign(:page_title, "SMTP Configuration")
     |> load_capabilities()
     |> assign(:capability_modal_open, false)
     |> assign(:settings_tab, :main)
     |> assign(:form, to_form(changeset))
     |> assign(:smtp_warnings, smtp_warnings(changeset))
     |> assign(:email_enabled, config.enabled)
     |> assign(:save_status, :idle)
     |> assign(:test_status, :idle)
     |> assign(:test_recipient, "")}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, assign(socket, :current_path, "/bo/channels/retrieval/email/smtp")}
  end

  @impl true
  def handle_event("open_capabilities", _params, socket) do
    socket =
      if socket.assigns[:capabilities_error] == true,
        do: load_capabilities(socket),
        else: socket

    {:noreply, assign(socket, :capability_modal_open, true)}
  end

  def handle_event("close_capabilities", _params, socket) do
    {:noreply, assign(socket, :capability_modal_open, false)}
  end

  def handle_event("switch_settings_tab", params, socket),
    do: ConnectionSettings.switch_settings_tab(params, socket)

  def handle_event("select_connector", %{"id" => id}, socket) do
    with %{} = selected <- Enum.find(socket.assigns.configs, &(to_string(&1.id) == id)),
         {:ok, snapshot} <-
           email_settings(socket, :snapshot, %{
             provider: @smtp_provider,
             selected_config_id: selected.id
           }) do
      socket = ConnectorSelection.refresh(socket, snapshot)
      config = current_email_config(socket)
      changeset = EmailConfig.changeset(config, %{})

      {:noreply,
       socket
       |> load_capabilities()
       |> assign(:settings_tab, :main)
       |> assign(:form, to_form(changeset))
       |> assign(:email_enabled, config.enabled)
       |> assign(:smtp_warnings, smtp_warnings(changeset))
       |> assign(:save_status, :idle)
       |> assign(:test_status, :idle)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Connector not found.")}
    end
  end

  def handle_event("new_connector", _params, socket) do
    case email_settings(socket, :snapshot, %{
           provider: @smtp_provider,
           selected_config_id: :new
         }) do
      {:ok, snapshot} ->
        socket = ConnectorSelection.refresh(socket, snapshot)
        changeset = EmailConfig.changeset(current_email_config(socket), %{})

        {:noreply,
         socket
         |> load_capabilities()
         |> assign(:settings_tab, :main)
         |> assign(:form, to_form(changeset))
         |> assign(:email_enabled, false)
         |> assign(:smtp_warnings, smtp_warnings(changeset))
         |> assign(:save_status, :idle)
         |> assign(:test_status, :idle)}

      _ ->
        {:noreply, put_flash(socket, :error, "Unable to load SMTP configuration.")}
    end
  end

  @impl true
  def handle_event("set_default_connector", %{"id" => id}, socket) do
    with {config_id, ""} <- Integer.parse(id),
         true <- Enum.any?(socket.assigns.configs, &(&1.id == config_id)),
         {:ok, snapshot} <- email_settings(socket, :set_default, %{id: config_id}) do
      {:noreply, assign(socket, :configs, snapshot.configs)}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Cannot designate this SMTP connector as default.")}
    end
  end

  @impl true
  def handle_event("validate", %{"email_config" => params}, socket) do
    changeset = validate_draft(socket, params)

    {:noreply,
     socket
     |> assign(:form, to_form(changeset))
     |> assign(:smtp_warnings, smtp_warnings(changeset))
     |> assign(:save_status, :idle)}
  end

  @impl true
  def handle_event("save", %{"email_config" => params}, socket) do
    config = current_email_config(socket)
    params = FileDeliverySettings.draft_params(params, ["file_delivery"], socket.assigns)
    # Preserve the current enabled state — it's controlled by activate/deactivate
    params_with_enabled = Map.put(params, "enabled", to_string(config.enabled))

    changeset =
      config
      |> EmailConfig.changeset(params_with_enabled)

    case save_email_settings(socket, changeset) do
      {:ok, result} ->
        {:noreply, apply_saved_settings(socket, result, :ok)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, show_save_rejection(socket, changeset)}

      {:error, :missing_encryption_key} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "Missing SYSTEM_CONFIG_ENCRYPTION_KEY; sensitive SMTP settings cannot be saved."
         )
         |> assign(:save_status, {:error, "Missing encryption key for sensitive settings."})}

      {:error, :invalid_encryption_key} ->
        {:noreply,
         socket
         |> put_flash(:error, "Invalid SYSTEM_CONFIG_ENCRYPTION_KEY format.")
         |> assign(:save_status, {:error, "Invalid encryption key configuration."})}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Failed to save email configuration.")
         |> assign(:save_status, {:error, inspect(reason)})}
    end
  end

  @impl true
  def handle_event("activate", _params, socket) do
    config = current_email_config(socket)

    result =
      if config.enabled do
        persist_email_settings(socket, %{"enabled" => "false"})
      else
        save_email_settings(socket, EmailConfig.changeset(config, %{"enabled" => "true"}))
      end

    case result do
      {:ok, result} ->
        {:noreply, apply_saved_settings(socket, result, :idle)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, show_save_rejection(socket, changeset, socket.assigns.form.source)}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Failed to update email status.")
         |> assign(:save_status, {:error, inspect(reason)})}
    end
  end

  @impl true
  def handle_event("test_connection", %{"recipient" => raw_recipient}, socket) do
    recipient = String.trim(raw_recipient)
    socket = assign(socket, :test_recipient, raw_recipient)

    cond do
      recipient == "" ->
        {:noreply,
         assign(socket, :test_status, {:error, "Enter a recipient email to send a test."})}

      not valid_email?(recipient) ->
        {:noreply,
         assign(socket, :test_status, {:error, "Recipient must be a valid email address."})}

      true ->
        send(self(), {:send_test, recipient, socket.assigns.selected_config_id})
        {:noreply, assign(socket, :test_status, :loading)}
    end
  end

  @impl true
  def handle_event("test_connection", _params, socket) do
    {:noreply, assign(socket, :test_status, {:error, "Enter a recipient email to send a test."})}
  end

  @impl true
  def handle_info({:send_test, recipient}, socket) do
    if length(socket.assigns.configs) <= 1,
      do: send_selected_test(recipient, socket),
      else: {:noreply, assign(socket, :test_status, {:error, "Select an SMTP connector."})}
  end

  def handle_info({:send_test, recipient, selected_id}, socket) do
    if selected_id != socket.assigns.selected_config_id do
      {:noreply, socket}
    else
      send_selected_test(recipient, socket)
    end
  end

  defp send_selected_test(recipient, socket) do
    result =
      try do
        cfg = current_email_config(socket)

        if cfg.enabled and not blank?(cfg.relay) do
          outgoing = %Outgoing{
            provider: @smtp_provider,
            channel_id: recipient,
            body:
              "This is a test email from your ZAQ instance. If you received this, email delivery is working correctly.",
            metadata: %{"subject" => "ZAQ — Email configuration test"},
            routing_context: test_routing_context(socket)
          }

          case outgoing
               |> Event.new(:channels, opts: [action: :deliver_outgoing])
               |> NodeRouter.dispatch() do
            %Event{response: {:ok, _receipt}} -> :ok
            %Event{response: {:error, reason}} -> {:error, format_email_error(reason)}
            _ -> {:error, "Email delivery returned an unexpected response."}
          end
        else
          {:error, "Email is not configured or disabled."}
        end
      rescue
        exception -> {:error, Exception.message(exception)}
      catch
        :exit, _reason ->
          Logger.warning("SMTP test delivery exited unexpectedly")
          {:error, "Email delivery failed unexpectedly. Check the server logs."}
      end

    test_status = result

    {:noreply, assign(socket, :test_status, test_status)}
  end

  defp apply_saved_settings(socket, result, save_status) do
    socket = ConnectorSelection.refresh(socket, result.snapshot)
    socket = if save_status == :ok, do: load_capabilities(socket), else: socket
    config = current_email_config(socket)
    changeset = EmailConfig.changeset(config, %{})

    socket
    |> assign(:email_enabled, config.enabled)
    |> assign(:form, to_form(changeset))
    |> assign(:smtp_warnings, smtp_warnings(changeset))
    |> assign(:save_status, save_status)
    |> maybe_put_runtime_pending(result.runtime)
  end

  defp show_save_rejection(socket, rejection, draft \\ nil) do
    socket = CapabilitySnapshot.recover(socket, rejection)

    changeset =
      if draft, do: revalidate_activation_draft(socket, draft, rejection), else: rejection

    changeset = %{changeset | action: :validate}
    message = format_changeset_errors(rejection)

    message =
      if draft && !socket.assigns.email_enabled && !socket.assigns.capabilities_error &&
           changeset.valid? &&
           Enum.all?(Keyword.keys(rejection.errors), &Map.has_key?(changeset.changes, &1)) do
        "Activation failed for the saved settings. #{message}. Save your changes before activating."
      else
        message
      end

    socket
    |> assign(:form, to_form(changeset))
    |> assign(
      :settings_tab,
      ConnectionSettings.tab_for_errors(
        socket.assigns.settings_tab,
        configuration_tab_errors(changeset)
      )
    )
    |> assign(:smtp_warnings, smtp_warnings(changeset))
    |> assign(:save_status, {:error, message})
  end

  defp revalidate_activation_draft(socket, draft, rejection) do
    enabled = Ecto.Changeset.get_field(rejection, :enabled)
    changeset = validate_draft(socket, Map.put(draft.params || %{}, "enabled", enabled))

    %{changeset | params: draft.params, changes: Map.delete(changeset.changes, :enabled)}
  end

  defp validate_draft(socket, params) do
    params = FileDeliverySettings.draft_params(params, ["file_delivery"], socket.assigns)
    changeset = EmailConfig.changeset(current_email_config(socket), params)
    file_settings = Ecto.Changeset.get_field(changeset, :file_delivery) || %{}

    changeset
    |> FileSettings.validate_changeset(
      file_settings,
      :file_delivery,
      socket.assigns.capabilities_snapshot
    )
    |> Map.put(:action, :validate)
  end

  defp configuration_tab_errors(changeset) do
    advanced_fields = [:file_delivery, :transport_mode, :tls_verify, :ca_cert_path]
    errors = if changeset.action, do: changeset.errors, else: []

    %{
      main: Enum.any?(errors, fn {field, _} -> field not in advanced_fields end),
      advanced: Enum.any?(errors, fn {field, _} -> field in advanced_fields end)
    }
  end

  defp format_changeset_errors(changeset) do
    ChangesetErrors.format(changeset, field_separator: " ")
  end

  defp format_email_error(reason) when is_binary(reason), do: reason

  defp format_email_error({:retries_exceeded, reason}) do
    retries_reason = format_retries_reason(reason)

    case reason do
      {:missing_requirement, _host, :auth} ->
        "SMTP authentication is unavailable. This usually means TLS negotiation failed before AUTH was offered. #{retries_reason}"

      {:missing_requirement, _host, :tls} ->
        "SMTP server requires TLS but TLS could not be established. #{retries_reason}"

      _ ->
        "Could not reach the SMTP server. #{retries_reason}"
    end
  end

  defp format_email_error({:network_failure, _}),
    do: "Network error while contacting the SMTP server."

  defp format_email_error({:temporary_failure, :tls_failed}),
    do: "TLS handshake failed. Check TLS verification mode or CA certificate path."

  defp format_email_error({:error, :missing_encryption_key}),
    do: "Missing SYSTEM_CONFIG_ENCRYPTION_KEY; cannot decrypt SMTP password."

  defp format_email_error({:error, :invalid_encryption_key}),
    do: "Invalid SYSTEM_CONFIG_ENCRYPTION_KEY; cannot decrypt SMTP password."

  defp format_email_error({:error, :invalid_ciphertext}),
    do:
      "Stored SMTP password cannot be decrypted. Please re-save the password with a valid encryption key."

  defp format_email_error(:invalid_ciphertext),
    do:
      "Stored SMTP password cannot be decrypted. Please re-save the password with a valid encryption key."

  defp format_email_error(:missing_encryption_key),
    do: "Missing SYSTEM_CONFIG_ENCRYPTION_KEY; cannot decrypt SMTP password."

  defp format_email_error(:invalid_encryption_key),
    do: "Invalid SYSTEM_CONFIG_ENCRYPTION_KEY; cannot decrypt SMTP password."

  defp format_email_error(reason), do: inspect(reason)

  defp format_retries_reason(nil), do: ""

  defp format_retries_reason(reason) do
    detail =
      cond do
        is_binary(reason) -> reason
        is_atom(reason) -> Atom.to_string(reason)
        true -> inspect(reason)
      end

    case detail do
      "" -> ""
      _ -> "Details: #{detail}"
    end
  end

  defp valid_email?(email), do: String.match?(email, ~r/^[^\s@]+@[^\s@]+\.[^\s@]+$/)

  defp smtp_warnings(changeset) do
    transport_mode = Ecto.Changeset.get_field(changeset, :transport_mode, "starttls")
    tls = Ecto.Changeset.get_field(changeset, :tls, "enabled")
    tls_verify = Ecto.Changeset.get_field(changeset, :tls_verify, "verify_peer")

    []
    |> maybe_add_warning(
      transport_mode == "ssl" and Ecto.Changeset.get_field(changeset, :port, 587) != 465,
      "smtp-warning-ssl-port",
      "SSL transport usually expects port 465."
    )
    |> maybe_add_warning(
      tls == "never",
      "smtp-warning-tls-never",
      "TLS is disabled. Credentials and message content can be exposed in transit."
    )
    |> maybe_add_warning(
      tls_verify == "verify_none",
      "smtp-warning-verify-none",
      "Certificate verification is disabled (verify_none). Use only in controlled environments."
    )
  end

  defp maybe_add_warning(warnings, false, _id, _message), do: warnings

  defp maybe_add_warning(warnings, true, id, message),
    do: warnings ++ [%{id: id, message: message}]

  defp current_email_config(socket), do: socket.assigns.email_config

  defp save_email_settings(_socket, %Ecto.Changeset{valid?: false} = changeset),
    do: {:error, changeset}

  defp save_email_settings(socket, %Ecto.Changeset{valid?: true} = changeset),
    do: persist_email_settings(socket, changeset.params || %{})

  defp persist_email_settings(socket, params) do
    email_settings(socket, :save, %{
      provider: @smtp_provider,
      selected_config_id: socket.assigns.selected_config_id,
      params: params
    })
  end

  defp load_capabilities(socket) do
    request = CapabilitySnapshot.request(@smtp_provider, socket.assigns.selected_config_id)
    CapabilitySnapshot.load(socket, request)
  end

  defp email_settings(socket, op, request) do
    event =
      Event.new(Map.put(request, :op, op), :engine,
        actor: BOActor.build(socket.assigns[:current_user]),
        opts: [action: :email_connector_settings, confidential: true]
      )

    case NodeRouter.dispatch(event) do
      %Event{response: response} -> response
      _ -> {:error, :engine_unavailable}
    end
  end

  defp maybe_put_runtime_pending(socket, :synced), do: socket

  defp maybe_put_runtime_pending(socket, {:pending, reason}) do
    put_flash(
      socket,
      :error,
      "SMTP settings saved, but runtime sync is pending: #{inspect(reason)}"
    )
  end

  defp test_routing_context(%{assigns: %{configs: configs, selected_config_id: id}})
       when length(configs) > 1 and is_integer(id),
       do: %{channel_config_id: id}

  defp test_routing_context(_socket), do: nil
end
