defmodule ZaqWeb.Live.BO.Communication.LinkedDeviceSetup do
  @moduledoc "Owns the provisional sign-in state for the shared channel configuration modal."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_private: 3, start_async: 3]

  alias Zaq.Event
  alias Zaq.RuntimeDeps
  alias ZaqWeb.Live.BO.AI.BOActor
  alias ZaqWeb.Live.DeviceSignInPolling

  @poll_event :observe_linked_device

  defmodule QRChallenge do
    @moduledoc false
    @derive {Inspect, only: [:type]}
    @enforce_keys [:value]
    defstruct [:value, :expires_at, type: :qr]
  end

  def init(socket), do: present(socket, %{phase: :ready})

  def start_or_retry(socket) do
    case {socket.assigns.linked_device_presentation.phase, socket.private[:linked_device_setup]} do
      {phase, nil} when phase in [:ready, :failed] ->
        attempt = %{id: make_ref(), session: nil}

        socket
        |> present(%{phase: :pending, summary: "Preparing QR code"})
        |> command(attempt, :begin)

      {:saved, %{operation: nil} = attempt} ->
        socket
        |> command(attempt, :retry)
        |> present(%{phase: :pending, summary: "Starting the saved connection…"})

      {:failed, %{operation: nil} = attempt} ->
        socket
        |> command(attempt, :retry)
        |> present(%{phase: :pending, summary: "Preparing QR code"})

      {:cancel_failed, %{operation: nil} = attempt} ->
        cancel(socket, attempt)

      _ ->
        socket
    end
  end

  def confirm(socket) do
    with %{phase: :authenticated, account: %{external_id: account}} <-
           socket.assigns.linked_device_presentation,
         %{operation: nil, session: session} = attempt when is_pid(session) <-
           socket.private[:linked_device_setup] do
      socket
      |> command(attempt, :confirm, %{account_id: account})
      |> present(%{phase: :pending, summary: "Saving this account…"})
    else
      _ -> socket
    end
  end

  def close(socket) do
    case {socket.assigns.linked_device_presentation.phase, socket.private[:linked_device_setup]} do
      {phase, _} when phase in [:cancelling, :cancel_failed, :begin_unconfirmed] ->
        {:keep_open, socket}

      {:saved, _} ->
        id = socket.assigns.linked_device_presentation.receipt.id
        {:close, socket} = finish_close(socket)
        {:pending_activation, id, socket}

      {_, nil} ->
        finish_close(socket)

      {_, %{operation: :confirm}} ->
        {:keep_open, socket}

      {_, %{operation: :begin}} ->
        {:keep_open, show_cancelling(socket)}

      {_, attempt} ->
        {:keep_open, cancel(socket, attempt)}
    end
  end

  def observe(socket, id, generation) do
    with {:ok, socket} <- DeviceSignInPolling.consume(socket, id, generation),
         %{id: ^id, operation: nil} = attempt <- socket.private[:linked_device_setup] do
      command(socket, attempt, :status)
    else
      _ -> socket
    end
  end

  def complete(socket, id, operation, result) do
    case socket.private[:linked_device_setup] do
      %{id: ^id, operation: ^operation} = attempt ->
        complete_command(socket, attempt, command_result(result))

      _ ->
        {:keep_open, socket}
    end
  end

  defp command_result({:ok, result}), do: result
  defp command_result({:exit, _}), do: {:error, :dispatch_unavailable}

  defp complete_command(socket, %{operation: :cancel}, {:ok, %{phase: :cancelled}}),
    do: finish_close(socket)

  defp complete_command(socket, %{operation: :cancel}, {:error, :pairing_expired}),
    do: finish_close(socket)

  defp complete_command(socket, %{operation: :cancel} = attempt, _result) do
    show_result(socket, attempt, %{
      phase: :cancel_failed,
      summary:
        "Couldn't confirm the sign-in ended. Retry cancellation. If it still fails, reload this page and check Linked devices in WhatsApp. Remove this device from your phone if it's listed."
    })
  end

  defp complete_command(socket, %{operation: :begin} = attempt, result),
    do: complete_begin(socket, attempt, result)

  defp complete_command(
         socket,
         %{session: session} = attempt,
         {:ok, %{session: session, phase: :saved, receipt: %{id: id}, runtime_pending: pending}}
       )
       when is_integer(id) do
    if pending do
      show_result(socket, attempt, %{
        phase: :saved,
        runtime_pending: true,
        receipt: %{id: id}
      })
    else
      {:close, socket} = finish_close(socket)
      {:saved, id, socket}
    end
  end

  defp complete_command(
         socket,
         %{session: session} = attempt,
         {:ok, %{session: session} = response}
       ) do
    show_result(socket, attempt, presentation(response))
  end

  defp complete_command(socket, _attempt, {:error, :pairing_expired}) do
    show_result(socket, nil, %{
      phase: :failed,
      summary: "This sign-in expired. Try again to generate a new code."
    })
  end

  defp complete_command(socket, attempt, _failure) do
    show_result(socket, attempt, unavailable())
  end

  defp complete_begin(socket, attempt, {:ok, %{session: session} = response})
       when is_pid(session) do
    attempt = %{attempt | session: session}

    if socket.assigns.linked_device_presentation.phase == :cancelling do
      {:keep_open, cancel(socket, attempt)}
    else
      show_result(socket, attempt, presentation(response))
    end
  end

  defp complete_begin(socket, attempt, {:error, {:service_unavailable, :channels}}),
    do: complete_begin(socket, attempt, {:error, :pairing_unavailable})

  defp complete_begin(socket, _attempt, {:error, reason})
       when reason in [:pairing_unavailable, :unauthorized, :unsupported, :invalid_request] do
    if socket.assigns.linked_device_presentation.phase == :cancelling do
      finish_close(socket)
    else
      show_result(socket, nil, unavailable())
    end
  end

  defp complete_begin(socket, attempt, _failure) do
    show_result(socket, attempt, %{
      phase: :begin_unconfirmed,
      summary: "Couldn't confirm whether sign-in started. Reload this page to end the attempt."
    })
  end

  defp unavailable, do: %{phase: :failed, summary: "Sign-in is unavailable. Try again."}

  defp show_result(socket, attempt, presentation) do
    attempt = if attempt, do: %{attempt | operation: nil}
    {:keep_open, socket |> put_private(:linked_device_setup, attempt) |> present(presentation)}
  end

  defp cancel(socket, attempt) do
    socket
    |> show_cancelling()
    |> command(attempt, :cancel)
  end

  defp show_cancelling(socket), do: present(socket, %{phase: :cancelling, summary: "Cancelling…"})

  defp finish_close(socket),
    do: {:close, socket |> put_private(:linked_device_setup, nil) |> init()}

  defp present(socket, presentation) do
    socket = assign(socket, :linked_device_presentation, presentation)

    case socket.private[:linked_device_setup] do
      %{id: id, session: session, operation: nil}
      when is_pid(session) and presentation.phase in [:pending, :challenge] ->
        DeviceSignInPolling.schedule_attempt(socket, id, @poll_event)

      _ ->
        DeviceSignInPolling.stop(socket)
    end
  end

  defp presentation(%{phase: :challenge, challenge: %QRChallenge{} = challenge} = response) do
    Map.put(presentation_summary(response), :challenge, challenge)
  end

  defp presentation(
         %{phase: :authenticated, account: %{external_id: number} = account} = response
       )
       when is_binary(number) do
    name = account[:display_name]
    account = %{external_id: number, display_name: if(is_binary(name), do: name)}
    Map.put(presentation_summary(response), :account, account)
  end

  defp presentation(%{phase: phase} = response) when phase in [:pending, :failed],
    do: presentation_summary(response)

  defp presentation(_), do: unavailable()

  defp presentation_summary(%{phase: phase, summary: summary}) when is_binary(summary),
    do: %{phase: phase, summary: summary}

  defp presentation_summary(%{phase: phase}), do: %{phase: phase}

  defp command(socket, attempt, operation, fields \\ %{}) do
    owner = self()
    actor = BOActor.build(socket.assigns.current_user)
    request = Map.merge(fields, %{op: operation, provider: socket.assigns.provider})
    request = if attempt.session, do: Map.put(request, :session, attempt.session), else: request

    event =
      Event.new(request, :channels,
        actor: actor,
        target_node: attempt.session && node(attempt.session),
        opts: [
          action: :authenticate_linked_device,
          confidential: true,
          pairing_owner: owner,
          pairing_attempt: attempt.id,
          rpc_timeout_ms: 45_000
        ]
      )

    socket
    |> put_private(:linked_device_setup, Map.put(attempt, :operation, operation))
    |> start_async({__MODULE__, attempt.id, operation}, fn -> dispatch(event) end)
  end

  defp dispatch(event) do
    case RuntimeDeps.node_router().dispatch(event).response do
      {:ok, %{phase: :challenge, challenge: %{type: :qr, value: value} = challenge} = response}
      when is_binary(value) ->
        expires_at = challenge[:expires_at]
        expires_at = if is_struct(expires_at, DateTime), do: expires_at
        {:ok, %{response | challenge: %QRChallenge{value: value, expires_at: expires_at}}}

      response ->
        response
    end
  rescue
    _ -> {:error, :dispatch_unavailable}
  catch
    _, _ -> {:error, :dispatch_unavailable}
  end
end
