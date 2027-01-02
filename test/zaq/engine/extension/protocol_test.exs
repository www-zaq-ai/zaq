defmodule Zaq.Engine.Extension.ProtocolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Protocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    HandoverPair,
    HealthResponse,
    ManagedTlsHello,
    ProtocolError,
    ReplacementHello,
    ZaqEnvelope
  }

  test "UI negotiation requires exactly one ui.v1 selection and bounds the complete envelope" do
    hello = %GatewayHello{capabilities: ~w(health.v1 ui.v1 licensing.v1)}

    assert {:hello, offer} = Protocol.hello("hello").payload
    assert Enum.count(offer.capabilities, &(&1 == "ui.v1")) == 1
    assert Enum.count(offer.capabilities, &(&1 == "validation.v1")) == 1
    refute "ui.v2" in offer.capabilities
    refute Enum.any?(offer.capabilities, &String.starts_with?(&1, "licensing."))

    assert Protocol.ui_limit(hello, 65_535) == nil
    assert Protocol.ui_limit(hello, 65_536) == 65_536
    assert Protocol.ui_limit(hello, 1_000_000) == 262_144

    for selection <- [[], ["ui.v2"], ["ui.v1-preview"], ["ui.v1", "ui.v1"]] do
      assert Protocol.ui_limit(%{hello | capabilities: ["health.v1" | selection]}, 262_144) == nil
    end
  end

  test "manual enrollment negotiation uses capabilities without a persistence prerequisite" do
    capabilities =
      ~w(actions.v1 actions.execution-timeout.v1 enrollment.v1 enrollment.manual.v1)

    hello = %GatewayHello{capabilities: capabilities}
    limits = %{max_reply_envelope_bytes: 65_536}

    assert [:manual] = Protocol.enrollment_features(hello, limits, 65_536)

    assert [:manual, :closure_auto] =
             Protocol.enrollment_features(
               %{hello | capabilities: capabilities ++ ["enrollment.closure.auto.v1"]},
               limits,
               65_536
             )

    for missing <- capabilities do
      selected = List.delete(capabilities, missing) ++ ["enrollment.closure.auto.v1"]

      assert [] =
               Protocol.enrollment_features(%{hello | capabilities: selected}, limits, 65_536)
    end

    assert [] = Protocol.enrollment_features(hello, nil, 65_536)

    assert %{payload: {:hello, offer}} = Protocol.hello(Ecto.UUID.generate())
    assert "enrollment.manual.v1" in offer.capabilities
    assert "enrollment.closure.auto.v1" in offer.capabilities
  end

  property "manual transfer requires both negotiated envelope limits to fit its payloads" do
    check all(
            reply_limit <- member_of([1_024, 65_535, 65_536, 65_537, 131_072]),
            envelope_limit <- integer(65_534..65_538),
            max_runs: 30
          ) do
      hello = %GatewayHello{
        capabilities:
          ~w(actions.v1 actions.execution-timeout.v1 enrollment.v1 enrollment.manual.v1)
      }

      features =
        Protocol.enrollment_features(
          hello,
          %{max_reply_envelope_bytes: reply_limit},
          envelope_limit
        )

      assert :manual in features == min(reply_limit, envelope_limit) >= 65_536
    end
  end

  test "managed identity requires a valid handover-capable gateway hello and matching replacement" do
    predecessor_id = "00000000-0000-4000-8000-000000000001"
    successor_id = "00000000-0000-4000-8000-000000000002"
    generation = "00000000-0000-4000-8000-000000000003"
    other_generation = "00000000-0000-4000-8000-000000000004"

    managed = %ManagedTlsHello{
      stream_id: successor_id,
      credential_generation: generation
    }

    hello = %GatewayHello{
      capabilities: ["health.v1", "tls-handover.v1"],
      managed_tls: managed
    }

    matching = %ReplacementHello{
      predecessor_stream_id: predecessor_id,
      credential_generation: generation
    }

    assert {:ok, ^managed} = Protocol.managed(hello, nil)
    assert {:ok, ^managed} = Protocol.managed(hello, matching)

    assert {:error, :incompatible_protocol} =
             Protocol.managed(hello, %{
               matching
               | credential_generation: other_generation
             })

    assert {:error, :incompatible_protocol} =
             Protocol.managed(hello, %{matching | predecessor_stream_id: successor_id})

    assert {:error, :incompatible_protocol} =
             Protocol.managed(
               hello,
               %{
                 matching
                 | credential_generation: other_generation,
                   predecessor_stream_id: successor_id
               }
             )

    assert {:error, :incompatible_protocol} =
             Protocol.managed(
               %{hello | capabilities: ["health.v1"]},
               matching
             )

    assert {:error, :incompatible_protocol} =
             Protocol.managed(%{hello | managed_tls: nil}, matching)

    assert {:error, :incompatible_protocol} =
             Protocol.managed(
               %{hello | managed_tls: %{managed | stream_id: "invalid"}},
               matching
             )

    assert {:error, :incompatible_protocol} =
             Protocol.managed(
               %{hello | managed_tls: %{managed | credential_generation: "invalid"}},
               matching
             )
  end

  property "managed replacement identity checks compare independently" do
    check all(
            [predecessor_suffix, successor_suffix, generation_suffix, other_suffix] <-
              uniq_list_of(integer(0..281_474_976_710_655), length: 4),
            max_runs: 40
          ) do
      uuid = fn suffix ->
        suffix
        |> Integer.to_string(16)
        |> String.downcase()
        |> then(&"00000000-0000-4000-8000-#{String.pad_leading(&1, 12, "0")}")
      end

      predecessor_id = uuid.(predecessor_suffix)
      successor_id = uuid.(successor_suffix)
      generation = uuid.(generation_suffix)
      other_generation = uuid.(other_suffix)

      managed = %ManagedTlsHello{
        stream_id: successor_id,
        credential_generation: generation
      }

      hello = %GatewayHello{capabilities: ["tls-handover.v1"], managed_tls: managed}

      replacement = %ReplacementHello{
        predecessor_stream_id: predecessor_id,
        credential_generation: generation
      }

      assert {:ok, ^managed} = Protocol.managed(hello, replacement)

      assert {:error, :incompatible_protocol} =
               Protocol.managed(
                 hello,
                 %{replacement | credential_generation: other_generation}
               )

      assert {:error, :incompatible_protocol} =
               Protocol.managed(
                 hello,
                 %{replacement | predecessor_stream_id: successor_id}
               )
    end
  end

  test "handover control envelopes carry the pair and unique round-trippable request IDs" do
    pair = %HandoverPair{
      predecessor_stream_id: "00000000-0000-4000-8000-000000000001",
      successor_stream_id: "00000000-0000-4000-8000-000000000002",
      credential_generation: "00000000-0000-4000-8000-000000000003"
    }

    kinds = [:handover_ready, :handover_cutover_ack, :handover_drained, :handover_close_ack]

    envelopes =
      for kind <- kinds, _call <- 1..2 do
        envelope = Protocol.handover(kind, pair)
        assert %ZaqEnvelope{protocol_version: 1, payload: {^kind, ^pair}} = envelope
        assert Ecto.UUID.cast(envelope.request_id) == {:ok, envelope.request_id}

        assert Regex.match?(
                 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
                 envelope.request_id
               )

        assert ZaqEnvelope.decode(ZaqEnvelope.encode(envelope)) == envelope
        envelope
      end

    assert length(Enum.uniq(Enum.map(envelopes, & &1.request_id))) == 8
  end

  property "negotiation never raises the local ceiling or accepts an unimplemented version" do
    check all(
            peer_limit <- integer(1_024..4_294_967_295),
            version <- integer(1..10),
            max_runs: 50
          ) do
      id = Ecto.UUID.generate()

      frame = %GatewayEnvelope{
        request_id: id,
        protocol_version: version,
        payload:
          {:hello,
           %GatewayHello{
             selected_version: version,
             capabilities: ["health.v1"],
             max_envelope_bytes: peer_limit
           }}
      }

      if version == 1 do
        assert {:ok, min(peer_limit, Protocol.max_envelope_bytes())} ==
                 Protocol.negotiate(frame, id)
      else
        assert {:error, :incompatible_protocol} == Protocol.negotiate(frame, id)
      end
    end
  end

  property "ready-state validation accepts only version one envelopes" do
    id = Ecto.UUID.generate()

    valid = %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:health_response, %HealthResponse{status: "ok"}}
    }

    assert :ok = Protocol.validate(valid)

    check all(version <- integer(2..4_294_967_295), max_runs: 50) do
      assert {:error, :incompatible_protocol} =
               Protocol.validate(%{valid | protocol_version: version})
    end

    assert {:error, :incompatible_protocol} = Protocol.validate(%{valid | protocol_version: 0})
  end

  test "a concrete unsupported version is rejected using a version-one envelope" do
    id = Ecto.UUID.generate()

    assert {:error, :incompatible_protocol} =
             Protocol.validate(%GatewayEnvelope{
               request_id: id,
               protocol_version: 2
             })

    assert %{
             request_id: ^id,
             protocol_version: 1,
             payload: {:error, %ProtocolError{code: :INCOMPATIBLE_PROTOCOL}}
           } = Protocol.reject(id, :incompatible_protocol)
  end

  property "rejections echo IDs only when bounded in UTF-8 bytes" do
    check all(
            unit <- member_of(["x", "é", "🐘", "x\u0301"]),
            count <- integer(1..256),
            max_runs: 50
          ) do
      id = String.duplicate(unit, count)
      expected_id = if byte_size(id) <= 128, do: id, else: ""
      frame = Protocol.reject(id, :invalid_envelope)

      assert frame.request_id == expected_id
      assert byte_size(ZaqEnvelope.encode(frame)) <= 1_024
    end
  end

  test "a single large grapheme cannot make its rejection exceed the negotiated floor" do
    id = "x" <> String.duplicate("\u0301", 512)
    frame = Protocol.reject(id, :invalid_envelope)
    assert frame.request_id == ""
    assert byte_size(ZaqEnvelope.encode(frame)) <= 1_024
  end
end
