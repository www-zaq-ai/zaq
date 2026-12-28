defmodule Zaq.Engine.Extension.ActionSessionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.{ActionProtocol, ActionSession}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionReply,
    ActionRequest,
    ExecuteAction,
    HealthRequest,
    ListActions,
    Relayed,
    ZaqEnvelope
  }

  test "unsupported operations leave an isolated session unchanged" do
    supervisor = start_supervised!({Task.Supervisor, []})
    id = Ecto.UUID.generate()
    limits = ActionProtocol.offer(262_144)
    base = ActionSession.new(supervisor)

    execute = %ExecuteAction{
      key: "arithmetic.add",
      arguments_json: ~s({"value":2.0,"amount":3.0}),
      mode: :SYNC
    }

    valid_request = %ActionRequest{timeout_ms: 1_000, operation: {:execute, execute}}

    assert {:error, :unsupported_operation, ^base} =
             ActionSession.request(base, id, valid_request)

    assert {nil, ^base} = ActionSession.take_next(base)
    assert Task.Supervisor.children(supervisor) == []
    refute_receive {:extension_action_completed, _, ^id, _}

    session = ActionSession.configure(base, limits, make_ref())

    for operation <- [nil, {:future, %{}}] do
      request = %ActionRequest{timeout_ms: 1_000, operation: operation}

      assert {:error, :unsupported_operation, ^session} =
               ActionSession.request(session, id, request)

      assert {nil, ^session} = ActionSession.take_next(session)
      assert Task.Supervisor.children(supervisor) == []
    end
  end

  test "failed SYNC and ASYNC admission report UNAVAILABLE and release all reservations" do
    for mode <- [:SYNC, :ASYNC] do
      supervisor = start_supervised!({Task.Supervisor, [max_children: 1]}, id: make_ref())
      parent = self()

      blocker =
        Task.Supervisor.async_nolink(supervisor, fn ->
          send(parent, {:admission_blocked, self()})
          receive do: (:release -> :ok)
        end)

      assert_receive {:admission_blocked, blocker_pid}
      blocker_monitor = Process.monitor(blocker_pid)
      on_exit(fn -> if Process.alive?(blocker_pid), do: send(blocker_pid, :release) end)
      limits = %{ActionProtocol.offer(262_144) | max_concurrent: 2}
      generation = make_ref()
      session = ActionSession.configure(ActionSession.new(supervisor), limits, generation)
      id = Ecto.UUID.generate()

      request = %ActionRequest{
        timeout_ms: 5_000,
        operation:
          {:execute,
           %ExecuteAction{
             key: "arithmetic.add",
             arguments_json: ~s({"value":2.0,"amount":3.0}),
             mode: mode
           }}
      }

      assert {:ok, session} = ActionSession.request(session, id, request)
      assert ActionSession.worker_down(session, make_ref()) == session
      assert session.workers == %{}
      assert {{1, frame}, session} = ActionSession.take_next(session)
      assert frame.request_id == id

      assert {:action_reply, %ActionReply{sequence: 1, outcome: {:failure, failure}}} =
               frame.payload

      assert failure.code == :UNAVAILABLE
      assert failure.effects_may_have_occurred == false
      assert session.used_slots == 1
      assert session.used_bytes == byte_size(ZaqEnvelope.encode(frame))
      assert {nil, ^session} = ActionSession.take_next(session)
      refute_receive {:extension_action_completed, ^generation, ^id, _}
      assert {:ok, session} = ActionSession.receipt(session, id, 1)
      assert session.used_slots == 0
      assert session.used_bytes == 0
      assert session.requests == %{}
      assert session.replies == %{}
      assert {:error, :invalid_envelope, ^session} = ActionSession.receipt(session, id, 1)
      assert {nil, ^session} = ActionSession.take_next(session)
      assert Enum.sort(Task.Supervisor.children(supervisor)) == [blocker_pid]
      send(blocker_pid, :release)
      assert Task.yield(blocker, 1_000) == {:ok, :ok}
      assert_receive {:DOWN, ^blocker_monitor, :process, ^blocker_pid, :normal}
    end
  end

  test "a due Health probe takes the next writer slot before queued Action replies" do
    generation = make_ref()
    id = Ecto.UUID.generate()
    limits = ActionProtocol.offer(262_144)
    session = ActionSession.configure(%ActionSession{}, limits, generation)

    request = %ActionRequest{
      timeout_ms: limits.max_timeout_ms + 1,
      operation: {:list, %ListActions{}}
    }

    assert {:ok, session} = ActionSession.request(session, id, request)

    state = %{
      phase: :ready,
      writer: %{pid: self()},
      generation: generation,
      writing: true,
      pending: nil,
      probe_due: false,
      scheduled: nil,
      deadline: nil,
      probe_timeout_ms: 5_000,
      first_probe: false,
      response_clock: fn -> 123_000 end,
      provider: %Zaq.Engine.Extension.ProviderExchange{},
      actions: session
    }

    {:noreply, state} = Extension.handle_info(:probe, state)
    assert state.probe_due
    deadline = state.deadline
    {:noreply, state} = Extension.handle_info({:extension_sent, generation}, state)

    assert %{writing: true, probe_due: false, pending: %{id: probe_id, started_at_us: 123_000}} =
             state

    assert state.deadline == deadline

    assert_received {:write,
                     %ZaqEnvelope{
                       request_id: ^probe_id,
                       payload: {:health_request, %HealthRequest{}}
                     }}

    assert {:noreply, ^state} =
             Extension.handle_info(
               {:extension_action_completed, make_ref(), Ecto.UUID.generate(), nil},
               state
             )

    refute_received {:write, _}
    refute_received :probe
    {:noreply, state} = Extension.handle_info({:extension_sent, generation}, state)
    assert_received {:write, %ZaqEnvelope{request_id: ^id, payload: {:action_reply, _}}}
    assert {:ok, _session} = ActionSession.receipt(state.actions, id, 1)
    Process.cancel_timer(elem(deadline, 0))
  end

  property "every invalid-operation reply reserves and releases its exact encoded envelope bytes" do
    check all(timeout <- integer(60_001..100_000), max_runs: 30) do
      limits = ActionProtocol.offer(262_144)
      generation = make_ref()
      session = ActionSession.configure(%ActionSession{}, limits, generation)
      id = Ecto.UUID.generate()
      request = %ActionRequest{timeout_ms: timeout, operation: {:list, %ListActions{}}}
      assert {:ok, session} = ActionSession.request(session, id, request)
      assert session.used_slots == 1
      assert {{1, frame}, session} = ActionSession.take_next(session)
      assert session.used_bytes == byte_size(ZaqEnvelope.encode(frame))
      assert {:ok, session} = ActionSession.receipt(session, id, 1)
      assert session.used_slots == 0
      assert session.used_bytes == 0
      assert session.requests == %{}
      assert {:error, :invalid_envelope, ^session} = ActionSession.receipt(session, id, 1)
    end
  end

  property "reply credits count encoded bytes across protobuf length boundaries" do
    check all(
            unit <- member_of(["x", "é", "🐘"]),
            count <-
              member_of([31, 32, 63, 64, 127, 128, 4_095, 4_096, 8_191, 8_192, 16_383, 16_384])
          ) do
      generation = make_ref()
      id = Ecto.UUID.generate()
      limits = ActionProtocol.offer(262_144)

      session = %ActionSession{
        limits: limits,
        generation: generation,
        requests: %{id => %{waiting: true, timer: nil, expires_at: nil}},
        used_slots: 1,
        used_bytes: limits.max_reply_envelope_bytes
      }

      json = Jason.encode!(String.duplicate(unit, count))
      session = ActionSession.complete(session, generation, id, {:result_json, json})
      assert {{1, frame}, session} = ActionSession.take_next(session)

      assert frame.payload ==
               {:action_reply, %ActionReply{sequence: 1, outcome: {:result_json, json}}}

      assert session.used_bytes == byte_size(ZaqEnvelope.encode(frame))
      assert {:ok, %{used_bytes: 0, used_slots: 0}} = ActionSession.receipt(session, id, 1)
    end
  end

  test "a 372-byte base64 result fits JSON but its encoded envelope exceeds the reservation" do
    supervisor = start_supervised!({Task.Supervisor, []})
    assert_base64_result_falls_back(supervisor, 372)
  end

  property "base64 JSON results fitting 512 bytes fall back when the protobuf envelope does not" do
    supervisor = start_supervised!({Task.Supervisor, []})

    check all(length <- integer(348..372), max_runs: 25) do
      assert_base64_result_falls_back(supervisor, length)
    end
  end

  defp assert_base64_result_falls_back(supervisor, length) do
    limits = %{ActionProtocol.offer(262_144) | max_reply_envelope_bytes: 512}
    generation = make_ref()
    session = ActionSession.configure(ActionSession.new(supervisor), limits, generation)
    id = Ecto.UUID.generate()

    request = %ActionRequest{
      timeout_ms: 5_000,
      operation:
        {:execute,
         %ExecuteAction{
           key: "general.encode_base64",
           arguments_json: Jason.encode!(%{"data" => String.duplicate("x", length)}),
           mode: :SYNC
         }}
    }

    assert {:ok, session} = ActionSession.request(session, id, request)
    [{ref, %{id: ^id, pid: worker_pid}}] = Map.to_list(session.workers)
    assert_receive {:extension_action_completed, ^generation, ^id, {:result_json, json}}, 5_000
    assert byte_size(json) <= 512
    assert Jason.decode!(json) == %{"encoded" => Base.encode64(String.duplicate("x", length))}

    success = %ZaqEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:action_reply, %ActionReply{sequence: 1, outcome: {:result_json, json}}}
    }

    assert byte_size(ZaqEnvelope.encode(success)) > 512

    session = ActionSession.complete(session, generation, id, {:result_json, json})
    assert_receive {:DOWN, ^ref, :process, ^worker_pid, _reason}, 5_000
    session = ActionSession.worker_down(session, ref)
    assert session.workers == %{}
    assert {{1, frame}, session} = ActionSession.take_next(session)
    assert frame.request_id == id

    assert {:action_reply,
            %ActionReply{
              sequence: 1,
              outcome: {:failure, %{code: :RESULT_TOO_LARGE, effects_may_have_occurred: true}}
            }} = frame.payload

    assert byte_size(ZaqEnvelope.encode(frame)) <= 512
    assert session.used_bytes == byte_size(ZaqEnvelope.encode(frame))
    assert {:ok, session} = ActionSession.receipt(session, id, 1)
    assert session.used_slots == 0
    assert session.used_bytes == 0
    assert session.requests == %{}
    assert session.replies == %{}
  end

  test "a known rejection requires a slot and at least 512 available bytes before enqueueing" do
    limits = ActionProtocol.offer(262_144)
    session = ActionSession.configure(%ActionSession{}, limits, make_ref())

    request = %ActionRequest{
      timeout_ms: limits.max_timeout_ms + 1,
      operation: {:list, %ListActions{}}
    }

    id = Ecto.UUID.generate()

    short = %{session | used_bytes: limits.max_unreceipted_bytes - 511}
    assert {:error, :resource_exhausted, ^short} = ActionSession.request(short, id, request)

    fits = %{short | used_bytes: short.used_bytes - 1}
    assert {:ok, session} = ActionSession.request(fits, id, request)
    assert {{1, _frame}, session} = ActionSession.take_next(session)
    assert {:ok, session} = ActionSession.receipt(session, id, 1)
    assert session.used_bytes == fits.used_bytes
    assert session.used_slots == fits.used_slots
  end

  test "ASYNC reservations are shared until each reply is receipted, then settle on terminal receipt" do
    supervisor = start_supervised!({Task.Supervisor, []})
    limits = %{ActionProtocol.offer(262_144) | max_unreceipted_replies: 2}
    generation = make_ref()
    peer = ActionSession.configure(ActionSession.new(supervisor), limits, generation)
    other = ActionSession.configure(ActionSession.new(supervisor), limits, make_ref())
    assert ActionSession.settled?(peer)

    id = Ecto.UUID.generate()

    request = %ActionRequest{
      timeout_ms: 5_000,
      operation:
        {:execute,
         %ExecuteAction{
           key: "arithmetic.add",
           arguments_json: ~s({"value":2.0,"amount":3.0}),
           mode: :ASYNC
         }}
    }

    assert {:ok, peer} = ActionSession.request(peer, id, request)
    refute ActionSession.settled?(peer)
    assert {{1, relayed}, peer} = ActionSession.take_next(peer)
    assert {:action_reply, %ActionReply{sequence: 1, outcome: {:relayed, _}}} = relayed.payload
    refute ActionSession.settled?(peer)

    other = ActionSession.share_usage(other, peer)
    rejected_id = Ecto.UUID.generate()

    invalid = %ActionRequest{
      timeout_ms: limits.max_timeout_ms + 1,
      operation: {:list, %ListActions{}}
    }

    assert {:error, :resource_exhausted, ^other} =
             ActionSession.request(other, rejected_id, invalid)

    assert {:ok, peer} = ActionSession.receipt(peer, id, 1)
    other = ActionSession.share_usage(other, peer)
    assert {:ok, other} = ActionSession.request(other, rejected_id, invalid)
    assert {{1, rejection}, other} = ActionSession.take_next(other)

    assert {:action_reply, %ActionReply{outcome: {:failure, %{code: :INVALID_ARGUMENT}}}} =
             rejection.payload

    assert {:ok, other} = ActionSession.receipt(other, rejected_id, 1)

    other = ActionSession.share_usage(other, peer)
    other = ActionSession.share_usage(other, nil)
    cleared_id = Ecto.UUID.generate()
    assert {:ok, other} = ActionSession.request(other, cleared_id, invalid)
    assert {{2, rejection}, other} = ActionSession.take_next(other)

    assert {:action_reply, %ActionReply{outcome: {:failure, %{code: :INVALID_ARGUMENT}}}} =
             rejection.payload

    assert {:ok, other} = ActionSession.receipt(other, cleared_id, 2)
    assert ActionSession.settled?(other)

    assert {nil, ^peer} = ActionSession.take_next(peer)
    refute ActionSession.settled?(peer)
    assert_receive {:extension_action_completed, ^generation, ^id, {:result_json, result}}, 5_000
    peer = ActionSession.complete(peer, generation, id, {:result_json, result})
    assert_receive {:DOWN, ref, :process, _pid, _reason}, 5_000
    peer = ActionSession.worker_down(peer, ref)
    assert {{2, terminal}, peer} = ActionSession.take_next(peer)
    assert terminal.request_id == id

    assert {:action_reply, %ActionReply{sequence: 2, outcome: {:result_json, result}}} =
             terminal.payload

    assert Jason.decode!(result) == %{"result" => 5.0}
    refute ActionSession.settled?(peer)
    assert {:ok, peer} = ActionSession.receipt(peer, id, 2)
    assert ActionSession.settled?(peer)
  end

  property "shared protobuf reply credits admit a rejection only at its 512-byte threshold" do
    supervisor = start_supervised!({Task.Supervisor, []})

    check all(offset <- integer(-3..3), max_runs: 12) do
      generation = make_ref()
      id = Ecto.UUID.generate()

      relayed = %ZaqEnvelope{
        request_id: id,
        protocol_version: 1,
        payload: {:action_reply, %ActionReply{sequence: 1, outcome: {:relayed, %Relayed{}}}}
      }

      relayed_bytes = byte_size(ZaqEnvelope.encode(relayed))

      limits = %{
        ActionProtocol.offer(262_144)
        | max_reply_envelope_bytes: 512,
          max_unreceipted_replies: 3,
          max_unreceipted_bytes: 512 + relayed_bytes + 512 + offset
      }

      peer = ActionSession.configure(ActionSession.new(supervisor), limits, generation)

      async_request = %ActionRequest{
        timeout_ms: 5_000,
        operation:
          {:execute,
           %ExecuteAction{
             key: "arithmetic.add",
             arguments_json: ~s({"value":2.0,"amount":3.0}),
             mode: :ASYNC
           }}
      }

      assert {:ok, peer} = ActionSession.request(peer, id, async_request)
      assert {{1, actual_relayed}, peer} = ActionSession.take_next(peer)
      assert actual_relayed == relayed
      other = ActionSession.configure(ActionSession.new(supervisor), limits, make_ref())
      other = ActionSession.share_usage(other, peer)

      request = %ActionRequest{
        timeout_ms: limits.max_timeout_ms + 1,
        operation: {:list, %ListActions{}}
      }

      rejected_id = Ecto.UUID.generate()

      if offset < 0 do
        assert {:error, :resource_exhausted, ^other} =
                 ActionSession.request(other, rejected_id, request)
      else
        assert {:ok, other} = ActionSession.request(other, rejected_id, request)
        assert {{1, frame}, other} = ActionSession.take_next(other)

        assert {:action_reply, %ActionReply{outcome: {:failure, %{code: :INVALID_ARGUMENT}}}} =
                 frame.payload

        assert {:ok, other} = ActionSession.receipt(other, rejected_id, 1)
        assert ActionSession.settled?(other)
      end

      assert_receive {:extension_action_completed, ^generation, ^id, {:result_json, result}},
                     5_000

      peer = ActionSession.complete(peer, generation, id, {:result_json, result})
      assert_receive {:DOWN, ref, :process, _pid, _reason}, 5_000
      peer = ActionSession.worker_down(peer, ref)
      assert {:ok, peer} = ActionSession.receipt(peer, id, 1)
      assert {{2, terminal}, peer} = ActionSession.take_next(peer)
      assert terminal.request_id == id

      assert {:action_reply, %ActionReply{sequence: 2, outcome: {:result_json, ^result}}} =
               terminal.payload

      assert {:ok, peer} = ActionSession.receipt(peer, id, 2)
      assert ActionSession.settled?(peer)
    end
  end

  test "a lost worker completion settles once with a safe failure instead of leaking its slot" do
    generation = make_ref()
    id = Ecto.UUID.generate()
    ref = make_ref()
    limits = ActionProtocol.offer(262_144)

    session = %ActionSession{
      limits: limits,
      generation: generation,
      requests: %{
        id => %{
          waiting: true,
          timer: nil,
          expires_at: System.monotonic_time(:millisecond) + 5_000
        }
      },
      workers: %{ref => %{id: id, generation: generation, pid: self()}},
      used_slots: 1,
      used_bytes: limits.max_reply_envelope_bytes
    }

    session = ActionSession.worker_down(session, ref)
    assert session.workers == %{}

    assert {{1, %{payload: {:action_reply, %{outcome: {:failure, failure}}}}}, session} =
             ActionSession.take_next(session)

    assert failure.code == :INTERNAL
    assert failure.effects_may_have_occurred
    assert ^session = ActionSession.complete(session, generation, id, {:result_json, "{}"})
    assert {:ok, session} = ActionSession.receipt(session, id, 1)
    assert session.used_slots == 0
    assert session.requests == %{}
  end

  test "an execution whose deadline elapsed before admission sends no RELAYED and starts no worker" do
    supervisor = start_supervised!({Task.Supervisor, []})
    limits = ActionProtocol.offer(262_144)
    session = ActionSession.configure(ActionSession.new(supervisor), limits, make_ref())
    id = Ecto.UUID.generate()

    request = %ActionRequest{
      timeout_ms: 1_000,
      operation:
        {:execute,
         %ExecuteAction{
           key: "arithmetic.add",
           arguments_json: ~s({"value":2.0,"amount":3.0}),
           mode: :ASYNC
         }}
    }

    received_at = System.monotonic_time(:millisecond) - request.timeout_ms
    assert {:ok, session} = ActionSession.request(session, id, request, received_at)

    assert {{1, %{payload: {:action_reply, %{outcome: {:failure, failure}}}}}, session} =
             ActionSession.take_next(session)

    assert failure.code == :DEADLINE_EXCEEDED
    refute failure.effects_may_have_occurred
    assert {nil, ^session} = ActionSession.take_next(session)
    assert session.workers == %{}
    assert Task.Supervisor.children(supervisor) == []
    assert {:ok, %{used_slots: 0, used_bytes: 0}} = ActionSession.receipt(session, id, 1)
  end
end
