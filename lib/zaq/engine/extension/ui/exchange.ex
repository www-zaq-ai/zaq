defmodule Zaq.Engine.Extension.UI.Exchange do
  @moduledoc false

  alias Zaq.Engine.Extension.Protocol
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiDiscover, UiInteract, UiRender, UiRequest}
  alias Zaq.Engine.Extension.UI.{Reply, Value}

  @max_pending 4
  defstruct [:limit, bindings?: false, revision: 0, pending: %{}]

  def timeout_ms(:discover, %UiDiscover{}), do: 5_000
  def timeout_ms(:render, %UiRender{}), do: 10_000
  def timeout_ms(:interact_read, %UiInteract{}), do: 10_000
  def timeout_ms(:interact_mutation, %UiInteract{}), do: 30_000
  def timeout_ms(:fetch, %UiInteract{}), do: 35_000
  def timeout_ms(_, _), do: nil

  def busy?(exchange, {caller, _tag}) do
    map_size(exchange.pending) >= @max_pending or
      Enum.any?(exchange.pending, fn {_id, entry} -> elem(entry.from, 0) == caller end)
  end

  def dispatch(exchange, generation, kind, message, deadline, from, scope) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      id = Ecto.UUID.generate()
      operation = if kind in [:discover, :render], do: kind, else: :interact
      request = %UiRequest{operation: {operation, message}, timeout_ms: remaining}
      frame = Protocol.ui_request(id, request)

      if IO.iodata_length(Protobuf.encode_to_iodata(frame)) <= exchange.limit do
        timer = Process.send_after(self(), {:ui_deadline, generation, id}, remaining)

        entry = %{
          kind: kind,
          deadline: deadline,
          timer: timer,
          monitor: Process.monitor(elem(from, 0)),
          from: from,
          revision: exchange.revision,
          scope: scope
        }

        {:ok, frame, %{exchange | pending: Map.put(exchange.pending, id, entry)}}
      else
        {:error, :too_large}
      end
    else
      {:error, :timeout}
    end
  end

  def invalidate(exchange, %{manifest_revision: revision}) do
    if Value.opaque_id?(revision) do
      {:ok, %{exchange | revision: exchange.revision + 1}}
    else
      {:error, :invalid_envelope}
    end
  end

  def receive_reply(exchange, id, reply, received_at, active?) do
    case Map.fetch(exchange.pending, id) do
      {:ok, %{deadline: deadline}} when received_at > deadline ->
        expire(exchange, id, :timeout)

      {:ok, entry} ->
        process_reply(exchange, id, entry, reply, active? and entry.revision == exchange.revision)

      :error ->
        exchange
    end
  end

  defp process_reply(exchange, id, entry, reply, current?) do
    operation = if mutation?(entry.kind), do: :interact_mutation, else: entry.kind

    scope =
      if entry.kind == :fetch, do: Keyword.put(entry.scope, :item_limit, 2), else: entry.scope

    case Reply.validate(reply, operation, scope) do
      {:ok, validated} when current? ->
        finish(exchange, id, entry, {:ok, validated})

      {:ok, %Reply{receipt: receipt}} when not is_nil(receipt) ->
        finish(exchange, id, entry, {:ok, %Reply{receipt: receipt}})

      {:ok, _validated} ->
        finish(exchange, id, entry, {:error, :stale})

      {:error, _reason} when operation == :interact_mutation ->
        finish(exchange, id, entry, {:error, :outcome_unknown})

      {:error, :invalid_effect} ->
        exchange

      {:error, _reason} = error ->
        finish(exchange, id, entry, error)
    end
  end

  def expire(exchange, id, reason) do
    case Map.fetch(exchange.pending, id) do
      {:ok, entry} -> finish(exchange, id, entry, lost_result(entry.kind, reason))
      :error -> exchange
    end
  end

  def disconnect(exchange) do
    for {_id, entry} <- exchange.pending do
      release(entry)
      GenServer.reply(entry.from, lost_result(entry.kind, :unavailable))
    end

    %__MODULE__{}
  end

  def caller_down(exchange, monitor) do
    case Enum.find(exchange.pending, fn {_id, entry} -> entry.monitor == monitor end) do
      {id, entry} ->
        release(entry)
        %{exchange | pending: Map.delete(exchange.pending, id)}

      nil ->
        exchange
    end
  end

  def monitors?(exchange, monitor),
    do: Enum.any?(exchange.pending, fn {_id, entry} -> entry.monitor == monitor end)

  def lost_result(kind, reason),
    do: {:error, if(mutation?(kind), do: :outcome_unknown, else: reason)}

  defp mutation?(kind), do: kind in [:interact_mutation, :fetch]

  defp finish(exchange, id, entry, result) do
    release(entry)
    GenServer.reply(entry.from, result)
    %{exchange | pending: Map.delete(exchange.pending, id)}
  end

  defp release(entry) do
    Process.cancel_timer(entry.timer)
    Process.demonitor(entry.monitor, [:flush])
  end
end
