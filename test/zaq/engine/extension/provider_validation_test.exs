defmodule Zaq.Engine.Extension.ProviderValidationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.{ActionProtocol, ProviderCatalog, ProviderExchange, ProviderFailure}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionArgumentIssue,
    ActionFailure,
    ActionReply,
    ExternalActionContext,
    GatewayEnvelope,
    Relayed
  }

  test "a structured rejection uses the terminal credit, never a larger relay" do
    failure = failure([issue("count"), issue("name")])
    {exchange, id, ref} = dispatch(:ASYNC, 600)
    assert {1, 2, 1_112} = ProviderExchange.usage(exchange)
    assert size(id, failure) > 512
    assert {:error, :invalid_envelope} = receive_failure(exchange, id, failure, 601)
    assert {:error, :invalid_envelope} = relay(exchange, id, 513)
    assert {:ok, accepted} = receive_failure(exchange, id, failure, 600)
    assert_received {^ref, {:error, %ProviderFailure{argument_issues: [_, _]}}}
    assert {0, 1, 600} = ProviderExchange.usage(accepted)
    {receipt, settled} = ProviderExchange.take_receipt(accepted)
    assert receipt.request_id == id
    assert {0, 0, 0} = ProviderExchange.usage(settled)
    assert ProviderExchange.settled?(settled)
  end

  test "outstanding and draining stream credits prevent over-admission until receipt" do
    {exchange, id, first} = dispatch(:ASYNC, 600)
    limits = %{exchange.limits | max_unreceipted_bytes: 1_112, max_unreceipted_replies: 2}
    exchange = %{exchange | limits: limits}
    {nil, busy, second} = enqueue(exchange, :SYNC)
    assert_received {^second, {:error, :busy}}
    assert {1, 2, 1_112} = ProviderExchange.usage(busy)
    failure = failure([issue("count", "Check this value.")])
    assert {:ok, rejected} = receive_failure(busy, id, failure, size(id, failure))
    assert_received {^first, {:error, %ProviderFailure{}}}
    {nil, blocked, third} = enqueue(rejected, :SYNC)
    assert_received {^third, {:error, :busy}}
    {_receipt, released} = ProviderExchange.take_receipt(blocked)
    {nil, draining, fourth} = enqueue(released, :ASYNC, {0, 1, 512})
    assert_received {^fourth, {:error, :busy}}
    {%{request_id: _}, admitted, last} = enqueue(draining, :ASYNC)
    assert {0, 0, 0} = admitted |> ProviderExchange.disconnect() |> ProviderExchange.usage()
    assert_received {^last, {:error, :outcome_unknown}}
  end

  test "bare failures stay at 512, structured ones at most 16384" do
    for {issues, limit} <- [{[], 512}, {[issue("count")], 16_384}] do
      {exchange, id, ref} = dispatch(:SYNC)
      failure = failure(issues)
      assert {:error, :invalid_envelope} = receive_failure(exchange, id, failure, limit + 1)
      assert {:ok, _} = receive_failure(exchange, id, failure, limit)
      assert_received {^ref, {:error, detail}}
      assert detail.argument_issues == issues
    end
  end

  test "no correction after relay, and the diagnostic does not change uncertainty" do
    {exchange, id, ref} = dispatch(:ASYNC)
    assert {:ok, relayed} = relay(exchange, id, 512)
    failure = failure([issue("count")])
    assert {:error, :invalid_envelope} = receive_failure(relayed, id, failure, 400)
    terminal = %{failure | effects_may_have_occurred: true}
    assert {:error, :invalid_envelope} = receive_failure(relayed, id, terminal, 513)
    assert {:ok, done} = receive_failure(relayed, id, terminal, 400)
    assert_received {^ref, {:error, detail}}
    assert detail.argument_issues == []
    assert detail.code == :INVALID_ARGUMENT
    assert ProviderFailure.reason(detail) == :outcome_unknown
    assert {0, 0, 0} = done |> ProviderExchange.disconnect() |> ProviderExchange.usage()
  end

  test "only up to 32 unique declared issues are disclosed and diagnostics stay bounded" do
    for count <- [1, 32, 33] do
      {exchange, id, ref} = dispatch(:SYNC)
      issues = for i <- 1..count, do: issue("key_#{i}", "Check this value.")
      failure = failure(issues)
      too_long = %{failure | safe_message: String.duplicate("x", 257)}

      assert {:error, :invalid_envelope} =
               receive_failure(exchange, id, too_long, size(id, too_long))

      assert {:ok, _} = receive_failure(exchange, id, failure, size(id, failure))
      assert_received {^ref, {:error, detail}}
      assert detail.argument_issues == if(count <= 32, do: issues, else: [])
      refute inspect(detail) =~ "Check this value."
    end
  end

  test "an encoded rejection fits at exactly the selected M, including the envelope overhead" do
    failure = failure([issue("count"), issue("name")])
    bytes = size(Ecto.UUID.generate(), failure)
    assert bytes > 512
    {exchange, id, _ref} = dispatch(:SYNC, bytes - 1)
    assert {:error, :invalid_envelope} = receive_failure(exchange, id, failure, size(id, failure))
    ProviderExchange.disconnect(exchange)
    {exchange, id, ref} = dispatch(:SYNC, bytes)
    assert {:ok, _} = receive_failure(exchange, id, failure, size(id, failure))
    assert_received {^ref, {:error, %ProviderFailure{argument_issues: [_, _]}}}
  end

  property "one bad issue discards optional details without changing the original failure" do
    check all(
            bad <-
              member_of([
                issue("count"),
                issue("other"),
                issue("name", " "),
                issue("name", "<x>"),
                issue("name", "a\nb"),
                issue("name", String.duplicate("x", 257))
              ])
          ) do
      {exchange, id, ref} = dispatch(:SYNC)
      failure = failure([issue("count"), bad])
      assert {:ok, _} = receive_failure(exchange, id, failure, size(id, failure))

      assert_received {^ref,
                       {:error,
                        %ProviderFailure{
                          code: :INVALID_ARGUMENT,
                          argument_issues: [],
                          effects_may_have_occurred: false
                        }}}
    end
  end

  defp dispatch(mode, max_reply \\ 32_768) do
    limits = %{ActionProtocol.offer(65_536) | max_reply_envelope_bytes: max_reply}
    keys = ~w(count name) ++ Enum.map(1..33, &"key_#{&1}")
    properties = Map.new(keys, &{&1, %{"type" => "string"}})
    schema = %{"type" => "object", "properties" => properties, "required" => []}
    entry = %{version: "1", input_schema: schema, output_schema: schema, required_permissions: []}
    catalog = %ProviderCatalog{revision: 1, entries: %{"gateway.test.read" => entry}}
    exchange = %ProviderExchange{catalog: catalog, limits: limits}
    {%{request_id: id}, active, ref} = enqueue(exchange, mode)
    {active, id, ref}
  end

  defp enqueue(exchange, mode, other_usage \\ {0, 0, 0}) do
    entry = exchange.catalog.entries["gateway.test.read"]

    target = %{
      key: "gateway.test.read",
      version: "1",
      contract: ProviderCatalog.contract(entry),
      authorize: fn -> :ok end
    }

    request =
      {target, %{}, %ExternalActionContext{}, mode, System.monotonic_time(:millisecond) + 10_000}

    wire = %{generation: make_ref(), limit: 65_536, other_usage: other_usage}
    ref = make_ref()
    assert {:ok, queued} = ProviderExchange.enqueue(exchange, request, {self(), ref})
    {frame, active} = ProviderExchange.take_request(queued, wire)
    {frame, active, ref}
  end

  defp issue(key, message \\ String.duplicate("é", 128)),
    do: %ActionArgumentIssue{argument: key, message: message}

  defp failure(issues),
    do: %ActionFailure{
      code: :INVALID_ARGUMENT,
      argument_issues: issues,
      safe_message: "Check arguments."
    }

  defp size(id, failure) do
    reply = %ActionReply{sequence: 1, outcome: {:failure, failure}}

    frame = %GatewayEnvelope{
      protocol_version: 1,
      request_id: id,
      payload: {:provider_action_reply, reply}
    }

    byte_size(GatewayEnvelope.encode(frame))
  end

  defp relay(exchange, id, bytes) do
    reply = %ActionReply{sequence: 1, outcome: {:relayed, %Relayed{}}}

    ProviderExchange.receive_reply(
      exchange,
      id,
      reply,
      bytes,
      System.monotonic_time(:millisecond),
      %{}
    )
  end

  defp receive_failure(exchange, id, failure, bytes) do
    reply = %ActionReply{sequence: exchange.sequence + 1, outcome: {:failure, failure}}

    ProviderExchange.receive_reply(
      exchange,
      id,
      reply,
      bytes,
      System.monotonic_time(:millisecond),
      %{}
    )
  end
end
