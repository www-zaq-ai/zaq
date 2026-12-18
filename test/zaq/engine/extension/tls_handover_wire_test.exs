defmodule Zaq.Engine.Extension.TlsHandoverWireTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    HandoverPair,
    ManagedTlsHello,
    ReplacementHello,
    TlsRotation,
    ZaqEnvelope,
    ZaqHello
  }

  @predecessor "11111111-1111-4111-8111-111111111111"
  @successor "22222222-2222-4222-8222-222222222222"
  @generation "33333333-3333-4333-8333-333333333333"
  @capabilities ["health.v1", "tls-handover.v1"]

  test "handover envelopes match shared wire fixtures" do
    fixtures =
      "test/support/extension_gateway/tls-handover-wire.txt"
      |> File.read!()
      |> String.split("\n", trim: true)

    assert length(fixtures) == 10

    for {line, index} <- Enum.with_index(fixtures, 1) do
      [direction, kind, encoded] = String.split(line)
      request_id = if kind == "hello", do: "hello", else: "control-#{index}"
      envelope = if direction == "zaq", do: ZaqEnvelope, else: GatewayEnvelope
      wire = Base.decode64!(encoded)

      expected =
        struct!(envelope,
          request_id: request_id,
          protocol_version: 1,
          payload: {String.to_existing_atom(kind), payload(direction, kind)}
        )

      assert envelope.decode(wire) == expected
      assert envelope.encode(expected) == wire
    end
  end

  defp payload("zaq", "hello") do
    %ZaqHello{
      supported_versions: [1],
      capabilities: @capabilities,
      max_envelope_bytes: 4096,
      replacement: %ReplacementHello{
        predecessor_stream_id: @predecessor,
        credential_generation: @generation
      }
    }
  end

  defp payload("gateway", "hello") do
    %GatewayHello{
      selected_version: 1,
      capabilities: @capabilities,
      max_envelope_bytes: 4096,
      managed_tls: %ManagedTlsHello{stream_id: @successor, credential_generation: @generation}
    }
  end

  defp payload("gateway", "tls_rotation"), do: %TlsRotation{credential_generation: @generation}

  defp payload(_direction, _kind) do
    %HandoverPair{
      predecessor_stream_id: @predecessor,
      successor_stream_id: @successor,
      credential_generation: @generation
    }
  end
end
