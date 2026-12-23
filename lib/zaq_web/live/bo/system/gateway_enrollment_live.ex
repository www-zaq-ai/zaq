defmodule ZaqWeb.Live.BO.System.GatewayEnrollmentLive do
  @moduledoc "Back Office controls for preparing, monitoring and recovering Portal enrollment."
  use ZaqWeb, :live_view

  import ZaqWeb.Components.ExtensionHealth, only: [extension_health: 1]

  alias Phoenix.LiveView.JS
  alias Zaq.{Event, NodeRouter}
  alias ZaqWeb.Components.DesignSystem.{Button, CardShell, Input, SecretInput}
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.BO.ExtensionHealthPolling

  @resumable_phases [:PENDING, :OUTCOME_UNKNOWN, :BINDING_WRITE_PENDING]
  @replacement_phases [:REJECTED, :CLOSED]
  @response_file_limit 16_384
  @status_refresh_delays [250, 750, 1_500, 3_000, 5_000, 8_000]
  @status_refresh_timeout 30_000

  @impl true
  def mount(_params, _session, socket) do
    if BOActor.super_admin?(socket.assigns.current_user) do
      socket =
        assign(socket,
          current_path: ~p"/bo/gateway-enrollment",
          progress: nil,
          error: nil,
          busy: nil,
          submitted_operation_id: nil,
          status_refresh: nil,
          form_operation_id: Ecto.UUID.generate()
        )
        |> allow_upload(:enrollment_response,
          accept: :any,
          max_entries: 1,
          max_file_size: @response_file_limit,
          validator: &validate_response_entry/1
        )
        |> ExtensionHealthPolling.attach()

      {:ok, if(connected?(socket), do: request(socket, :status), else: socket)}
    else
      {:ok, redirect(socket, to: ~p"/bo/system-config")}
    end
  end

  @impl true
  def handle_event(_event, _params, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_event("status", _params, socket), do: {:noreply, request(socket, :status)}

  def handle_event(event, _params, %{assigns: %{status_refresh: refresh}} = socket)
      when event in ["start", "resume"] and not is_nil(refresh),
      do: {:noreply, socket}

  def handle_event("prepare", _params, socket) do
    if can_prepare?(socket.assigns),
      do: {:noreply, request(socket, :prepare)},
      else: {:noreply, socket}
  end

  def handle_event(
        "start",
        %{"operation_id" => id, "installation_id" => installation, "token" => token} = params,
        socket
      ) do
    predecessor = predecessor_id(socket.assigns.progress)
    operation = start_operation(socket.assigns.progress, params["mode"])

    if id == socket.assigns.form_operation_id and
         (params["predecessor"] || "") == (predecessor || "") and
         can_start?(socket.assigns) and start_mode_allowed?(operation, socket.assigns.progress) do
      {:noreply,
       request(socket, operation, %{
         operation_id: id,
         installation_id: installation,
         token: token,
         expected_previous_operation_id: predecessor
       })}
    else
      {:noreply, socket}
    end
  end

  def handle_event("validate_response", _params, socket), do: {:noreply, socket}

  def handle_event("remove_response", %{"ref" => ref}, socket) do
    upload = socket.assigns.uploads.enrollment_response

    if Enum.any?(upload.entries, &(&1.ref == ref)),
      do: {:noreply, cancel_upload(socket, :enrollment_response, ref)},
      else: {:noreply, socket}
  end

  def handle_event("import_response", %{"operation_id" => id}, socket) do
    if can_import?(socket.assigns.progress, id) do
      {:noreply, import_response(socket, id)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("resume", _params, socket) do
    if can_resume?(socket.assigns) do
      {:noreply, request(socket, :resume, %{operation_id: socket.assigns.progress.operation_id})}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:refresh_enrollment_status, ref},
        %{assigns: %{status_refresh: %{ref: ref}, busy: nil}} = socket
      ) do
    {:noreply, dispatch_request(socket, :status, %{}, {:automatic_enrollment_status, ref})}
  end

  def handle_info(
        {:enrollment_status_deadline, ref},
        %{assigns: %{status_refresh: %{ref: ref}}} = socket
      ) do
    socket =
      if socket.assigns.busy == :status do
        socket
        |> cancel_async({:automatic_enrollment_status, ref})
        |> show_error(:outcome_unknown)
      else
        socket
      end

    {:noreply, stop_status_refresh(socket)}
  end

  def handle_info({message, _ref}, socket)
      when message in [:refresh_enrollment_status, :enrollment_status_deadline],
      do: {:noreply, socket}

  @impl true
  def handle_async(:gateway_enrollment, {:ok, {:ok, progress}}, socket) do
    socket =
      maybe_refresh_status(socket, settling?(progress, socket.assigns.submitted_operation_id))

    {:noreply, put_progress(socket, progress)}
  end

  def handle_async(:gateway_enrollment, {:ok, {:error, :unauthorized}}, socket),
    do: {:noreply, push_navigate(socket, to: ~p"/bo/system-config")}

  def handle_async(:gateway_enrollment, {:ok, {:error, reason}}, socket) do
    socket = maybe_refresh_status(socket, reason in [:outcome_unknown, :invalid_reply])
    {:noreply, show_error(socket, reason)}
  end

  def handle_async(:gateway_enrollment, {:exit, _reason}, socket) do
    socket = maybe_refresh_status(socket, true)
    {:noreply, show_error(socket, :outcome_unknown)}
  end

  def handle_async(
        {:automatic_enrollment_status, ref},
        result,
        %{assigns: %{status_refresh: %{ref: ref}}} = socket
      ),
      do: {:noreply, finish_status_read(socket, result)}

  def handle_async({:automatic_enrollment_status, _ref}, _result, socket), do: {:noreply, socket}

  defp put_progress(socket, progress) do
    socket = discard_old_upload(socket, progress)

    socket =
      if progress.phase in @replacement_phases and
           progress.operation_id == socket.assigns.form_operation_id,
         do: assign(socket, :form_operation_id, Ecto.UUID.generate()),
         else: socket

    assign(socket, progress: progress, busy: nil, error: nil)
  end

  defp maybe_refresh_status(%{assigns: %{busy: action}} = socket, true)
       when action in [:start, :resume] do
    ref = make_ref()

    deadline =
      Process.send_after(self(), {:enrollment_status_deadline, ref}, @status_refresh_timeout)

    socket
    |> assign(:status_refresh, %{
      ref: ref,
      deadline: deadline,
      operation_id: socket.assigns.submitted_operation_id,
      delays: @status_refresh_delays
    })
    |> schedule_status_read()
  end

  defp maybe_refresh_status(socket, _), do: socket

  defp schedule_status_read(%{assigns: %{status_refresh: %{delays: []}}} = socket),
    do: stop_status_refresh(socket)

  defp schedule_status_read(%{assigns: %{status_refresh: refresh}} = socket) do
    [delay | remaining] = refresh.delays
    Process.send_after(self(), {:refresh_enrollment_status, refresh.ref}, delay)
    assign(socket, :status_refresh, %{refresh | delays: remaining})
  end

  defp stop_status_refresh(%{assigns: %{status_refresh: nil}} = socket), do: socket

  defp stop_status_refresh(%{assigns: %{status_refresh: refresh}} = socket) do
    Process.cancel_timer(refresh.deadline)
    assign(socket, :status_refresh, nil)
  end

  defp finish_status_read(socket, {:ok, {:ok, %{operation_id: nil, phase: phase}}})
       when phase in [:UNPREPARED, :PREPARED],
       do: socket |> assign(:busy, nil) |> schedule_status_read()

  defp finish_status_read(socket, {:ok, {:ok, progress}}) do
    socket = put_progress(socket, progress)

    if settling?(progress, socket.assigns.status_refresh.operation_id),
      do: schedule_status_read(socket),
      else: stop_status_refresh(socket)
  end

  defp finish_status_read(socket, {:ok, {:error, :unauthorized}}),
    do: socket |> stop_status_refresh() |> push_navigate(to: ~p"/bo/system-config")

  defp finish_status_read(socket, {:ok, {:error, %{code: :BUSY}}}),
    do: finish_status_read(socket, {:ok, {:error, :busy}})

  defp finish_status_read(socket, {:ok, {:error, reason}})
       when reason in [:busy, :unavailable, :outcome_unknown, :invalid_reply],
       do: socket |> show_error(reason) |> schedule_status_read()

  defp finish_status_read(socket, {:ok, {:error, reason}}),
    do: socket |> show_error(reason) |> stop_status_refresh()

  defp finish_status_read(socket, {:exit, _reason}),
    do: finish_status_read(socket, {:ok, {:error, :outcome_unknown}})

  defp settling?(%{phase: phase, operation_id: id, failure: failure}, id)
       when is_binary(id) and phase in @resumable_phases do
    not match?(%{code: code} when code in [:PORTAL_AUTHENTICATION, :PORTAL_FORBIDDEN], failure)
  end

  defp settling?(_, _), do: false

  defp show_error(socket, reason) do
    operation = socket.assigns.busy

    error = %{
      message: error_message(reason, operation),
      correctable?: invalid_start?(reason, operation)
    }

    assign(socket, busy: nil, error: error)
  end

  defp request(socket, operation, params \\ %{}) do
    socket
    |> stop_status_refresh()
    |> assign(error: nil, submitted_operation_id: params[:operation_id])
    |> dispatch_request(operation, params, :gateway_enrollment)
  end

  defp dispatch_request(socket, operation, params, task) do
    event =
      params
      |> Map.put(:operation, operation)
      |> Event.new(:engine,
        actor: %{user_id: socket.assigns.current_user.id},
        opts: [action: :extension_enrollment, confidential: true]
      )

    socket
    |> assign(:busy, operation)
    |> start_async(task, fn -> NodeRouter.dispatch(event).response end)
  end

  defp import_response(socket, id) do
    with true <- response_selected?(socket.assigns.uploads.enrollment_response),
         {[_], []} <- uploaded_entries(socket, :enrollment_response),
         [{:ok, artifact}] <-
           consume_uploaded_entries(socket, :enrollment_response, &read_response/2) do
      request(socket, :import_enrollment_result, %{operation_id: id, artifact: artifact})
    else
      [{:error, reason}] -> show_error(socket, reason)
      _ -> show_error(socket, :response_upload_incomplete)
    end
  end

  defp validate_response_entry(%{client_name: name, client_size: size}) when is_binary(name) do
    cond do
      String.downcase(Path.extname(name), :ascii) != ".zaq" -> {:error, :wrong_extension}
      size <= 0 -> {:error, :empty_file}
      true -> :ok
    end
  end

  defp validate_response_entry(_), do: {:error, :wrong_extension}

  defp read_response(%{path: path}, entry) do
    result =
      with :ok <- validate_response_entry(entry) do
        case File.open(path, [:read, :binary], &IO.binread(&1, @response_file_limit + 1)) do
          {:ok, :eof} ->
            {:error, :empty_file}

          {:ok, bytes} when is_binary(bytes) and byte_size(bytes) in 1..@response_file_limit ->
            {:ok, bytes}

          _ ->
            {:error, :response_upload_incomplete}
        end
      end

    {:ok, result}
  end

  defp response_selected?(%{entries: [%{valid?: true} = entry]} = upload) do
    upload_errors(upload) == [] and upload_errors(upload, entry) == []
  end

  defp response_selected?(_), do: false

  defp discard_old_upload(socket, %{operation_id: id} = progress) do
    if match?(%{operation_id: ^id}, socket.assigns.progress) and can_import?(progress, id) do
      socket
    else
      Enum.reduce(socket.assigns.uploads.enrollment_response.entries, socket, fn entry, acc ->
        cancel_upload(acc, :enrollment_response, entry.ref)
      end)
    end
  end

  defp can_prepare?(%{error: nil, progress: %{phase: :UNPREPARED}}), do: true
  defp can_prepare?(_), do: false

  defp can_start?(%{
         error: error,
         progress: %{phase: phase, portal_url: url, identity: identity} = progress
       })
       when phase in [:PREPARED | @replacement_phases] do
    is_binary(url) and not is_nil(identity) and not progress.cleanup_pending and
      (start_mode_allowed?(:start, progress) or start_mode_allowed?(:begin_manual, progress)) and
      (is_nil(error) or error.correctable?)
  end

  defp can_start?(_), do: false

  defp predecessor_id(%{phase: phase, operation_id: id}) when phase in @replacement_phases,
    do: id

  defp predecessor_id(_), do: nil

  defp start_operation(%{phase: :PREPARED}, "manual"), do: :begin_manual

  defp start_operation(%{phase: :PREPARED}, mode) when mode in [nil, "automatic"], do: :start

  defp start_operation(%{phase: phase, mode: :MANUAL}, mode)
       when phase in @replacement_phases and mode in [nil, "manual"],
       do: :begin_manual

  defp start_operation(%{phase: phase, mode: :AUTOMATIC}, mode)
       when phase in @replacement_phases and mode in [nil, "automatic"],
       do: :start

  defp start_operation(_, _), do: nil

  defp start_mode_allowed?(:start, %{phase: :PREPARED}), do: true
  defp start_mode_allowed?(:begin_manual, %{phase: :PREPARED, manual_supported: true}), do: true

  defp start_mode_allowed?(:start, %{mode: :AUTOMATIC, guarded_start: true} = progress),
    do: is_binary(predecessor_id(progress))

  defp start_mode_allowed?(:begin_manual, %{mode: :MANUAL, manual_supported: true} = progress),
    do: is_binary(predecessor_id(progress))

  defp start_mode_allowed?(_, _), do: false

  defp retry_message(%{phase: phase} = progress) when phase in @replacement_phases do
    case {progress.mode, predecessor_id(progress)} do
      {:AUTOMATIC, id} when is_binary(id) and not progress.guarded_start ->
        "The connected Gateway has not enabled guarded automatic retries. Enable that capability on Gateway, then choose Check status."

      {:MANUAL, id} when is_binary(id) and not progress.manual_supported ->
        "This installation uses Manual enrollment. Reconnect with a Gateway that supports manual enrollment, then choose Check status."

      {mode, id} when mode not in [:AUTOMATIC, :MANUAL] or not is_binary(id) ->
        "The original enrollment method or attempt could not be confirmed. Choose Check status before retrying."

      _ ->
        nil
    end
  end

  defp retry_message(_), do: nil

  defp method_label(%{mode: :AUTOMATIC}), do: "Automatic"
  defp method_label(%{mode: :MANUAL}), do: "Manual (two files)"
  defp method_label(_), do: nil

  defp can_import?(%{phase: :MANUAL_REQUEST_READY, operation_id: id, manual_supported: true}, id),
    do: true

  defp can_import?(
         %{phase: :OUTCOME_UNKNOWN, operation_id: id, mode: :AUTOMATIC, guarded_start: true},
         id
       ),
       do: true

  defp can_import?(_, _), do: false

  defp can_download?(%{phase: :MANUAL_REQUEST_READY, operation_id: id, manual_supported: true}),
    do: is_binary(id)

  defp can_download?(_), do: false

  defp invalid_start?(:invalid_argument, :start), do: true
  defp invalid_start?(:invalid_argument, :begin_manual), do: true
  defp invalid_start?(%{code: :INVALID_ARGUMENT}, :start), do: true
  defp invalid_start?(%{code: :INVALID_ARGUMENT}, :begin_manual), do: true
  defp invalid_start?(_reason, _operation), do: false

  defp can_resume?(%{error: nil, progress: %{operation_id: id} = progress}) when is_binary(id),
    do:
      progress.mode != :MANUAL and
        (progress.phase in @resumable_phases or progress.cleanup_pending)

  defp can_resume?(_), do: false

  defp status_text(nil), do: "Enrollment status unavailable"
  defp status_text(%{phase: :UNPREPARED}), do: "Identity not prepared"
  defp status_text(%{phase: :PREPARED}), do: "Ready for a Portal token"
  defp status_text(%{phase: :PENDING}), do: "Enrollment accepted; waiting for Portal"
  defp status_text(%{phase: :OUTCOME_UNKNOWN}), do: "Portal outcome unknown"

  defp status_text(%{phase: :BINDING_WRITE_PENDING}),
    do: "Verified binding awaiting durable storage"

  defp status_text(%{phase: :ENROLLED}), do: "Enrolled"
  defp status_text(%{phase: :REJECTED}), do: "Enrollment rejected"
  defp status_text(%{phase: :MANUAL_REQUEST_READY}), do: "Request ready"
  defp status_text(%{phase: :CLOSED}), do: "Enrollment attempt closed"

  defp error_message(:outcome_unknown, :status),
    do: "Status could not be read. Check status again."

  defp error_message(reason, _) when reason in [:outcome_unknown, :invalid_reply],
    do: "The result is unknown. Check status before trying again."

  defp error_message(:unsupported, _), do: "Gateway enrollment is not enabled on this connection."
  defp error_message(:busy, _), do: "Gateway is busy. Check status again shortly."

  defp error_message(reason, _)
       when reason in [:wrong_extension, :empty_file, :response_upload_incomplete],
       do: response_error(reason)

  defp error_message(:signed_response_too_large, :import_enrollment_result),
    do: "Signed response exceeds the 12 KiB protocol limit."

  defp error_message(reason, :import_enrollment_result)
       when reason in [:invalid_argument, :INVALID_ARGUMENT],
       do: "The Portal response file is invalid. Download it again in Portal."

  defp error_message(reason, _) when reason in [:invalid_argument, :INVALID_ARGUMENT],
    do: "Check the installation ID and the one-time token format."

  defp error_message(%{code: code, retry_after_seconds: delay}, operation) do
    message = error_message(code, operation)
    if delay, do: "#{message} Try again in #{delay} seconds.", else: message
  end

  defp error_message(:BUSY, operation), do: error_message(:busy, operation)
  defp error_message(:CONFIGURATION, _), do: "Check the Gateway and ZAQ Portal configuration."

  defp error_message(code, _) when code in [:PORTAL_AUTHENTICATION, :PORTAL_FORBIDDEN],
    do: "Portal rejected authorization. Check the installation, fingerprint and token in Portal."

  defp error_message(code, _) when code in [:CONFLICT, :NOT_FOUND, :PORTAL_CONFLICT],
    do:
      "The installation or attempt no longer matches. Check status and confirm the installation in Portal."

  defp error_message(:PORTAL_REJECTED, _), do: "Portal rejected the enrollment request."
  defp error_message(:PORTAL_TEMPORARY, _), do: "Portal is temporarily unavailable."
  defp error_message(:INVALID_BINDING, _), do: "Gateway could not verify the Portal binding."

  defp error_message(:RETRY_WINDOW_ELAPSED, _),
    do: "The Portal retry window has elapsed. Confirm the installation state in Portal."

  defp error_message(_, _), do: "Gateway is unavailable. Check status again."

  defp response_error(:wrong_extension), do: "Choose a Portal response file ending in .zaq."
  defp response_error(:empty_file), do: "The response file is empty. Download it again in Portal."
  defp response_error(:too_many_files), do: "Choose one Portal response file."
  defp response_error(:too_large), do: "The selected file exceeds the 16 KiB limit."

  defp response_error(_),
    do: "The upload did not finish. Choose the response file again and retry."
end
