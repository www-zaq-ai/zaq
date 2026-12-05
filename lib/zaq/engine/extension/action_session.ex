defmodule Zaq.Engine.Extension.ActionSession do
  @moduledoc """
  Transient Action admission, worker accounting and reply-credit ledger.
  Disconnect discards transport state. The Engine-owned worker pool retains
  live IDs and capacity across runtime restarts. Receipts acknowledge encoded
  envelopes, not business success.
  """

  alias Zaq.Engine.Extension.{ActionProtocol, Actions, ActionWorkers}
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{ActionReply, Relayed, ZaqEnvelope}
  alias Zaq.Event

  @failure_credit_bytes 512
  @relayed_credit_bytes 512

  defstruct limits: nil,
            generation: nil,
            execution_timeout?: false,
            enrollment_state_cas?: false,
            action_supervisor: nil,
            requests: %{},
            workers: %{},
            replies: %{},
            sequence: 0,
            used_slots: 0,
            used_bytes: 0,
            other_slots: 0,
            other_bytes: 0

  @type t :: %__MODULE__{}

  @doc "Uses a task supervisor whose lifetime is independent of the stream runtime."
  @spec new(Supervisor.supervisor()) :: t()
  def new(action_supervisor), do: %__MODULE__{action_supervisor: action_supervisor}

  @doc "Counts the other stream's reserved and outstanding reply credits."
  def share_usage(session, nil), do: %{session | other_slots: 0, other_bytes: 0}

  def share_usage(session, other),
    do: %{session | other_slots: other.used_slots, other_bytes: other.used_bytes}

  @doc "Whether all operation replies and receipts have settled on this stream."
  def settled?(session), do: map_size(session.requests) == 0 and map_size(session.replies) == 0

  @doc "Starts a fresh transport generation while retaining live worker monitors."
  @spec configure(t(), term(), reference() | nil, boolean()) :: t()
  @spec configure(t(), term(), reference() | nil, boolean(), boolean()) :: t()
  def configure(
        session,
        limits,
        generation,
        execution_timeout? \\ false,
        enrollment_state_cas? \\ false
      ) do
    Enum.each(session.requests, fn {_id, request} -> cancel(request.timer) end)
    Enum.each(session.replies, fn {_seq, reply} -> cancel(reply.timer) end)

    %{
      new(session.action_supervisor)
      | limits: limits,
        generation: generation,
        execution_timeout?: execution_timeout?,
        enrollment_state_cas?: enrollment_state_cas?,
        workers: session.workers
    }
  end

  @doc "Reserves reply capacity and admits an Action against its monotonic receipt time."
  @spec request(t(), String.t(), struct(), integer()) :: {:ok, t()} | {:error, atom(), t()}
  def request(session, id, request, received_at \\ System.monotonic_time(:millisecond))

  def request(%{limits: nil} = session, _id, _request, _received_at),
    do: {:error, :unsupported_operation, session}

  def request(session, id, request, received_at) do
    cond do
      not ActionProtocol.valid_id?(id) or active?(session, id) ->
        {:error, :invalid_envelope, session}

      is_nil(request.operation) ->
        {:error, :unsupported_operation, session}

      true ->
        admit(session, id, request, received_at)
    end
  end

  defp admit(session, id, request, received_at) do
    case ActionProtocol.invocation(request, session.limits, session.execution_timeout?) do
      {:ok, invocation, mode} ->
        expires_at = received_at + request.timeout_ms

        invocation =
          if request.interrupt_on_timeout,
            do: %{invocation | execution_deadline_ms: expires_at},
            else: invocation

        invocation = %{invocation | enrollment_state_cas: session.enrollment_state_cas?}
        admit_invocation(session, id, invocation, mode, expires_at)

      {:error, :unsupported_operation} ->
        {:error, :unsupported_operation, session}

      {:error, code} ->
        reject_request(session, id, code)
    end
  end

  defp admit_invocation(session, id, invocation, mode, expires_at) do
    cond do
      System.monotonic_time(:millisecond) >= expires_at ->
        reject_request(session, id, :DEADLINE_EXCEEDED)

      worker_available?(session) ->
        dispatch_invocation(session, id, invocation, mode, expires_at)

      true ->
        reject_request(session, id, :RESOURCE_EXHAUSTED)
    end
  end

  defp worker_available?(session) do
    # The sole runtime serializes admission; a task start takes the slot.
    active = Enum.count(Task.Supervisor.children(session.action_supervisor), &Process.alive?/1)
    active < session.limits.max_concurrent
  end

  defp dispatch_invocation(session, id, invocation, mode, expires_at) do
    with {:ok, reserved} <- reserve(session, id, mode, session.limits.max_reply_envelope_bytes),
         {:ok, pid} <- dispatch(session, id, invocation, expires_at) do
      {:ok, track_worker(reserved, id, pid, mode, expires_at)}
    else
      {:error, :resource_exhausted, _session} ->
        reject_request(session, id, :RESOURCE_EXHAUSTED)

      {:error, :invalid_envelope} ->
        {:error, :invalid_envelope, session}

      {:error, :deadline_exceeded} ->
        reject_request(session, id, :DEADLINE_EXCEEDED)

      {:error, :unavailable} ->
        reject_request(session, id, :UNAVAILABLE)
    end
  end

  defp reject_request(session, id, code) do
    with {:ok, session} <- reserve(session, id, :SYNC, @failure_credit_bytes),
         do: {:ok, finish(session, id, Actions.failure(code), @failure_credit_bytes)}
  end

  defp reserve(session, id, mode, terminal_bytes) do
    slots = if mode == :ASYNC, do: 2, else: 1
    bytes = terminal_bytes + if(mode == :ASYNC, do: @relayed_credit_bytes, else: 0)

    if session.used_slots + session.other_slots + slots <= session.limits.max_unreceipted_replies and
         session.used_bytes + session.other_bytes + bytes <= session.limits.max_unreceipted_bytes do
      entry = %{waiting: true, timer: nil, expires_at: nil}

      {:ok,
       %{
         session
         | requests: Map.put(session.requests, id, entry),
           used_slots: session.used_slots + slots,
           used_bytes: session.used_bytes + bytes
       }}
    else
      {:error, :resource_exhausted, session}
    end
  end

  defp dispatch(session, id, invocation, expires_at) do
    event =
      Event.new(invocation, :engine,
        type: :async,
        trace_id: id,
        opts: [action: :extension_action, confidential: true, track_dispatch: true],
        assigns: %{extension_owner: self(), extension_generation: session.generation}
      )

    ActionWorkers.dispatch(session.action_supervisor, event, expires_at)
  end

  defp track_worker(session, id, pid, mode, expires_at) do
    ref = Process.monitor(pid)
    remaining = max(expires_at - System.monotonic_time(:millisecond), 0)
    timer = Process.send_after(self(), {:action_deadline, session.generation, id}, remaining)
    entry = %{session.requests[id] | timer: timer, expires_at: expires_at}
    worker = %{id: id, generation: session.generation, pid: pid}

    session = %{
      session
      | requests: Map.put(session.requests, id, entry),
        workers: Map.put(session.workers, ref, worker)
    }

    if mode == :ASYNC,
      do: enqueue(session, id, {:relayed, %Relayed{}}, @relayed_credit_bytes),
      else: session
  end

  @doc "Settles a waiting invocation once; late or old-generation completions are ignored."
  @spec complete(t(), reference(), String.t(), term()) :: t()
  def complete(%{generation: generation} = session, generation, id, outcome) do
    case session.requests[id] do
      %{waiting: true, expires_at: expires_at} ->
        outcome =
          if expires_at && System.monotonic_time(:millisecond) >= expires_at,
            do: Actions.failure(:DEADLINE_EXCEEDED, true),
            else: outcome

        finish(session, id, outcome)

      _ ->
        session
    end
  end

  def complete(session, _generation, _id, _outcome), do: session

  @doc "Stops waiting without cancelling execution or freeing its worker capacity."
  @spec deadline(t(), reference(), String.t()) :: t()
  def deadline(session, generation, id),
    do: complete(session, generation, id, Actions.failure(:DEADLINE_EXCEEDED, true))

  @doc "Removes a dead worker's monitor and settles an invocation missing a completion."
  @spec worker_down(t(), reference()) :: t()
  def worker_down(session, ref) do
    case Map.pop(session.workers, ref) do
      {nil, _} ->
        session

      {%{id: id, generation: generation}, workers} ->
        complete(%{session | workers: workers}, generation, id, Actions.failure(:INTERNAL, true))
    end
  end

  defp finish(session, id, outcome),
    do: finish(session, id, outcome, session.limits.max_reply_envelope_bytes)

  defp finish(session, id, outcome, reservation) do
    entry = session.requests[id]
    cancel(entry.timer)

    session = %{
      session
      | requests: Map.put(session.requests, id, %{entry | waiting: false, timer: nil})
    }

    enqueue(session, id, outcome, reservation)
  end

  defp enqueue(session, id, outcome, reservation) do
    sequence = session.sequence + 1
    frame = envelope(id, sequence, outcome)
    size = encoded_size(frame)
    {frame, size} = bounded_frame(frame, size, reservation)
    reply = %{id: id, bytes: size, frame: frame, timer: nil, writing: false}

    %{
      session
      | sequence: sequence,
        replies: Map.put(session.replies, sequence, reply),
        used_bytes: session.used_bytes - reservation + size
    }
  end

  defp bounded_frame(frame, size, reservation) when size <= reservation, do: {frame, size}

  defp bounded_frame(frame, _size, _reservation) do
    replacement =
      envelope(
        frame.request_id,
        elem(frame.payload, 1).sequence,
        Actions.failure(:RESULT_TOO_LARGE, true)
      )

    {replacement, encoded_size(replacement)}
  end

  defp encoded_size(frame), do: frame |> Protobuf.encode_to_iodata() |> IO.iodata_length()

  defp envelope(id, sequence, outcome),
    do: %ZaqEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:action_reply, %ActionReply{sequence: sequence, outcome: outcome}}
    }

  @doc false
  @spec take_next(t()) :: {nil | {pos_integer(), ZaqEnvelope.t()}, t()}
  def take_next(session) do
    queued =
      session.replies
      |> Enum.filter(fn {_seq, reply} -> not reply.writing end)
      |> Enum.min_by(&elem(&1, 0), fn -> nil end)

    case queued do
      nil ->
        {nil, session}

      {seq, reply} ->
        timer =
          Process.send_after(
            self(),
            {:action_receipt_deadline, session.generation, seq},
            session.limits.receipt_timeout_ms
          )

        {{seq, reply.frame},
         %{
           session
           | replies:
               Map.put(session.replies, seq, %{reply | frame: nil, timer: timer, writing: true})
         }}
    end
  end

  @doc "Releases only the exact outstanding reply's credits; malformed or duplicate receipts fail closed."
  @spec receipt(t(), String.t(), non_neg_integer()) :: {:ok, t()} | {:error, atom(), t()}
  def receipt(session, id, sequence) do
    case session.replies[sequence] do
      %{id: ^id, writing: true} = reply ->
        cancel(reply.timer)

        session = %{
          session
          | replies: Map.delete(session.replies, sequence),
            used_bytes: session.used_bytes - reply.bytes,
            used_slots: session.used_slots - 1
        }

        {:ok, retire_request(session, id)}

      _ ->
        {:error, :invalid_envelope, session}
    end
  end

  defp retire_request(session, id) do
    if match?(%{waiting: false}, session.requests[id]) and
         not Enum.any?(session.replies, fn {_seq, reply} -> reply.id == id end) do
      %{session | requests: Map.delete(session.requests, id)}
    else
      session
    end
  end

  defp active?(session, id),
    do:
      Map.has_key?(session.requests, id) or
        Enum.any?(session.workers, fn {_ref, worker} -> worker.id == id end) or
        ActionWorkers.active?(session.action_supervisor, id)

  defp cancel(nil), do: :ok
  defp cancel(timer), do: Process.cancel_timer(timer)
end
