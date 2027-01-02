defmodule Zaq.Engine.Extension.ProviderExchange do
  @moduledoc """
  Originates bounded Action calls on a negotiated managed stream.

  A local timeout or caller exit releases the waiter, but not the wire
  correlation. Late terminal replies still have to be validated and receipted.
  Non-UI disclosure checks belong to the process waiting for the reply.
  """

  alias Zaq.Engine.Extension.{
    ActionJson,
    Protocol,
    ProviderCatalog,
    ProviderFailure,
    ProviderSchema
  }

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionFailure,
    ActionReceipt,
    ActionReply,
    ActionRequest,
    ExecuteAction,
    ExternalActionContext,
    Relayed
  }

  @small_reply_bytes 512
  @validation_reply_bytes 16_384
  @max_sequence 18_446_744_073_709_551_615
  @failure_codes ~w(INVALID_ARGUMENT UNKNOWN_ACTION PERMISSION_DENIED RESOURCE_EXHAUSTED
                    DEADLINE_EXCEEDED ACTION_FAILED RESULT_NOT_SERIALIZABLE RESULT_TOO_LARGE
                    UNAVAILABLE INTERNAL)a
  defstruct limits: nil,
            catalog: %ProviderCatalog{},
            waiting: :queue.new(),
            pending: %{},
            receipts: :queue.new(),
            sequence: 0,
            slots: 0,
            bytes: 0

  @doc "Shares outbound reservations across managed successors and draining predecessors."
  def usage(%__MODULE__{} = exchange),
    do: {map_size(exchange.pending), exchange.slots, exchange.bytes}

  @doc "Whether all outstanding requests and pending receipts have been drained."
  def settled?(exchange),
    do:
      map_size(exchange.pending) == 0 and :queue.is_empty(exchange.receipts) and
        :queue.is_empty(exchange.waiting)

  @doc "Waits for the stream writer without reserving a request ID or admitting a wire call."
  def enqueue(%{limits: nil}, _, _), do: {:error, :unavailable}

  def enqueue(%{limits: limits} = exchange, request, from) do
    if :queue.len(exchange.waiting) + map_size(exchange.pending) < limits.max_concurrent do
      {:ok, %{exchange | waiting: :queue.in({request, from}, exchange.waiting)}}
    else
      {:error, :busy}
    end
  end

  @doc "Checks the current catalog and deadline when the writer is available."
  def take_request(exchange, wire) do
    case :queue.out(exchange.waiting) do
      {:empty, _} ->
        {nil, exchange}

      {{:value, {request, from}}, waiting} ->
        admit(%{exchange | waiting: waiting}, request, from, wire)
    end
  end

  defp admit(exchange, request, {caller, _} = from, wire) do
    with true <- Process.alive?(caller),
         {target, _, _, _, deadline} <- request,
         {:ok, _} <- remaining(exchange.limits, deadline),
         {:ok, entry} <- resolve(exchange.catalog, target),
         :ok <- permission_admission(entry, target, from, exchange.catalog.revision, wire),
         :ok <- authorize_binding(target, wire),
         {:ok, frame, next} <- dispatch(exchange, request, from, wire, entry) do
      {frame, next}
    else
      false ->
        take_request(exchange, wire)

      {:error, _} = error ->
        GenServer.reply(from, error)
        take_request(exchange, wire)

      {:check_permissions, keys} ->
        {target, _, _, _, _} = request
        waiting = :queue.in_r({request, from}, exchange.waiting)

        {{:check_permissions, {from, exchange.catalog.revision}, target, keys},
         %{exchange | waiting: waiting}}
    end
  end

  defp permission_admission(%{required_permissions: []}, _target, _from, _revision, _wire),
    do: :ok

  defp permission_admission(_entry, _target, from, revision, %{
         permission_result:
           {{from, revision}, {:error, {:provider_access, :permission_denied, _} = denial}},
         publication: publication,
         generation: generation
       }),
       do: {:error, {:provider_permission_denied, publication, {generation, revision}, denial}}

  defp permission_admission(_entry, _target, from, revision, %{
         permission_result: {{from, revision}, result}
       }),
       do: result

  defp permission_admission(
         %{required_permissions: keys},
         %{source_authorized?: true},
         _from,
         _revision,
         _wire
       ),
       do: {:check_permissions, keys}

  defp permission_admission(
         %{required_permissions: keys},
         %{ui_authorization: {_, _, _, _}},
         _from,
         _revision,
         _wire
       ),
       do: {:check_permissions, keys}

  defp permission_admission(_entry, _target, _from, _revision, _wire),
    do: {:error, :action_not_authorized}

  defp authorize_binding(%{ui_authorization: auth}, %{authorize_binding: authorize}),
    do: authorize.(auth)

  defp authorize_binding(%{ui_authorization: _}, _wire),
    do: {:error, :unavailable}

  defp authorize_binding(_request, _wire), do: :ok

  defp dispatch(
         exchange,
         {target, args, context, mode, deadline},
         from,
         %{generation: generation, limit: envelope_limit, other_usage: other_usage},
         entry
       ) do
    with true <-
           match?(%ExternalActionContext{}, context) and
             ExternalActionContext.encode(context) |> byte_size() <= 4_096,
         true <- ProviderSchema.valid?(entry.input_schema, args),
         {:ok, timeout} <- remaining(exchange.limits, deadline),
         {:ok, reservation} <- reserve(exchange, mode, other_usage),
         {:ok, args} <- ActionJson.encode(args, exchange.limits.max_json_depth, envelope_limit),
         {:ok, frame} <-
           request(
             exchange.catalog.revision,
             target.key,
             args,
             context,
             mode,
             timeout,
             envelope_limit
           ) do
      id = frame.request_id
      timer = Process.send_after(self(), {:provider_deadline, generation, id}, timeout)

      entry = %{
        schema: entry.output_schema,
        revision: exchange.catalog.revision,
        authorization: Map.take(target, [:source_authorized?, :ui_authorization]),
        generation: generation,
        required_permissions: entry.required_permissions,
        properties: entry.input_schema["properties"],
        relay?: false,
        reservation: reservation,
        mode: mode,
        from: from,
        deadline: System.monotonic_time(:millisecond) + timeout,
        timer: timer
      }

      {:ok, frame,
       %{
         exchange
         | pending: Map.put(exchange.pending, id, entry),
           slots: exchange.slots + elem(reservation, 0),
           bytes: exchange.bytes + elem(reservation, 1)
       }}
    else
      false -> {:error, :invalid_argument}
      :error -> {:error, :invalid_argument}
      {:error, _} = error -> error
    end
  end

  @doc "Accepts a reply for the originating stream and queues its exact receipt."
  def receive_reply(
        exchange,
        id,
        %ActionReply{sequence: sequence, outcome: outcome},
        bytes,
        at,
        wire
      ) do
    with true <- sequence == exchange.sequence + 1 and sequence <= @max_sequence,
         {:ok, call} <- Map.fetch(exchange.pending, id),
         {:ok, settled, result, reservation} <- result(exchange.limits, call, outcome, bytes) do
      receipt =
        Protocol.provider_frame(id, :provider_action_receipt, %ActionReceipt{sequence: sequence})

      exchange = release_unused_credit(exchange, call, settled, reservation)

      exchange = %{
        exchange
        | sequence: sequence,
          receipts: :queue.in({receipt, reservation}, exchange.receipts)
      }

      {:ok, accept_reply(exchange, id, call, settled, result, at, wire)}
    else
      _ -> {:error, :invalid_envelope}
    end
  end

  defp release_unused_credit(exchange, %{mode: :ASYNC, relay?: false}, true, {1, _}) do
    %{exchange | slots: exchange.slots - 1, bytes: exchange.bytes - @small_reply_bytes}
  end

  defp release_unused_credit(exchange, _call, _settled, _reservation), do: exchange

  defp accept_reply(exchange, id, call, true, result, at, wire) do
    result =
      cond do
        at >= call.deadline -> {:error, :outcome_unknown}
        is_nil(call.from) -> nil
        true -> disclose(result, call, exchange.catalog.revision, wire)
      end

    finish(call, result)
    %{exchange | pending: Map.delete(exchange.pending, id)}
  end

  defp accept_reply(exchange, id, call, false, _result, _at, _wire),
    do: put_in(exchange.pending[id], %{call | relay?: true})

  defp disclose({:error, %ProviderFailure{} = failure}, call, revision, wire) do
    if Map.get(wire, :catalog_settled?, true) and call.revision == revision and
         failure.code not in [:PERMISSION_DENIED, :UNKNOWN_ACTION] do
      disclose_failure(failure, call, wire)
    else
      {:error, ProviderFailure.reason(failure)}
    end
  end

  defp disclose(result, _call, _revision, _wire), do: result

  defp disclose_failure(failure, %{authorization: %{ui_authorization: _} = auth}, wire) do
    if authorize_binding(auth, wire) == :ok,
      do: {:error, failure},
      else: {:error, ProviderFailure.reason(failure)}
  end

  defp disclose_failure(
         failure,
         %{authorization: %{source_authorized?: true}, required_permissions: []} = call,
         _wire
       ),
       do: {:error, %{failure | disclosure: {call.generation, call.revision}}}

  defp disclose_failure(failure, _call, _wire), do: {:error, ProviderFailure.reason(failure)}

  @doc "Hands the next receipt to the stream writer and releases the corresponding reservation."
  def take_receipt(exchange) do
    case :queue.out(exchange.receipts) do
      {{:value, {frame, {slots, bytes}}}, receipts} ->
        {frame,
         %{
           exchange
           | receipts: receipts,
             slots: exchange.slots - slots,
             bytes: exchange.bytes - bytes
         }}

      {:empty, _} ->
        {nil, exchange}
    end
  end

  @doc "Reports local timeout without losing the outstanding reply and reservation."
  def expire(exchange, id) do
    case Map.fetch(exchange.pending, id) do
      {:ok, %{from: from} = call} when not is_nil(from) ->
        finish(call, {:error, :outcome_unknown})
        put_in(exchange.pending[id], %{call | from: nil, timer: nil})

      _ ->
        exchange
    end
  end

  @doc "Releases callers when the stream loses authority while preserving terminal receipts."
  def retire(exchange) do
    for {_, from} <- :queue.to_list(exchange.waiting),
        do: GenServer.reply(from, {:error, :unavailable})

    exchange = Enum.reduce(Map.keys(exchange.pending), exchange, &expire(&2, &1))
    %{exchange | waiting: :queue.new(), catalog: %ProviderCatalog{}}
  end

  @doc "Discards all correlation on disconnect. An admitted Action may have run."
  def disconnect(exchange) do
    retire(exchange)
    %__MODULE__{}
  end

  defp resolve(catalog, %{catalog_revision: revision}) when revision != catalog.revision,
    do: {:error, :unavailable}

  defp resolve(catalog, %{key: key, version: version, contract: contract}) do
    case Map.fetch(catalog.entries, key) do
      {:ok, %{version: ^version} = entry} ->
        if ProviderCatalog.contract(entry) == contract,
          do: {:ok, entry},
          else: {:error, :unavailable}

      _ ->
        {:error, :unavailable}
    end
  end

  defp resolve(_, _), do: {:error, :invalid_argument}

  defp remaining(nil, _deadline), do: {:error, :unavailable}

  defp remaining(limits, deadline) do
    timeout = min(limits.max_timeout_ms, deadline - System.monotonic_time(:millisecond))
    if timeout > 0, do: {:ok, timeout}, else: {:error, :deadline_exceeded}
  end

  defp reserve(exchange, mode, {other_calls, other_slots, other_bytes})
       when mode in [:SYNC, :ASYNC] do
    limits = exchange.limits

    {slots, bytes} =
      if mode == :SYNC,
        do: {1, limits.max_reply_envelope_bytes},
        else: {2, limits.max_reply_envelope_bytes + @small_reply_bytes}

    if map_size(exchange.pending) + other_calls < limits.max_concurrent and
         exchange.slots + other_slots + slots <= limits.max_unreceipted_replies and
         exchange.bytes + other_bytes + bytes <= limits.max_unreceipted_bytes do
      {:ok, {slots, bytes}}
    else
      {:error, :busy}
    end
  end

  defp reserve(_, _, _), do: {:error, :invalid_argument}

  defp request(revision, key, args, context, mode, timeout, limit) do
    request = %ActionRequest{
      timeout_ms: timeout,
      provider_catalog_revision: revision,
      operation:
        {:execute, %ExecuteAction{key: key, arguments_json: args, mode: mode, context: context}}
    }

    frame = Protocol.provider_frame(Ecto.UUID.generate(), :provider_action_request, request)

    if IO.iodata_length(Protobuf.encode_to_iodata(frame)) <= limit,
      do: {:ok, frame},
      else: {:error, :too_large}
  end

  defp result(_limits, %{mode: :ASYNC, relay?: false}, {:relayed, %Relayed{}}, bytes)
       when bytes <= @small_reply_bytes,
       do: {:ok, false, nil, {1, @small_reply_bytes}}

  defp result(limits, %{mode: mode, relay?: relay?, schema: schema}, {:result_json, json}, bytes)
       when (mode == :SYNC or relay?) and bytes <= limits.max_reply_envelope_bytes do
    with {:ok, value} <- ActionJson.decode_object(json, limits.max_json_depth),
         true <- ProviderSchema.valid?(schema, value) do
      {:ok, true, {:ok, value}, {1, limits.max_reply_envelope_bytes}}
    end
  end

  defp result(limits, call, {:failure, %ActionFailure{} = failure}, bytes) do
    structured? = ProviderFailure.structured?(failure, call)

    limit =
      if structured?,
        do: min(@validation_reply_bytes, limits.max_reply_envelope_bytes),
        else: @small_reply_bytes

    if bytes <= limit and valid_failure?(failure) and
         valid_effects?(call, failure.effects_may_have_occurred) do
      reservation =
        if call.mode == :ASYNC and not call.relay? and not structured?,
          do: call.reservation,
          else: {1, limits.max_reply_envelope_bytes}

      {:ok, true, {:error, ProviderFailure.from_wire(failure, call)}, reservation}
    end
  end

  defp result(_, _, _, _), do: :error

  defp valid_failure?(failure),
    do:
      failure.code in @failure_codes and is_nil(failure.http_not_dispatched_reason) and
        byte_size(failure.safe_message) <= 256 and String.valid?(failure.safe_message)

  defp valid_effects?(%{relay?: true}, effects?), do: effects?
  defp valid_effects?(%{mode: :ASYNC}, effects?), do: not effects?
  defp valid_effects?(_call, _effects?), do: true

  defp finish(%{from: nil}, _result), do: :ok

  defp finish(%{from: from, timer: timer}, result) do
    Process.cancel_timer(timer)
    GenServer.reply(from, result)
  end
end
