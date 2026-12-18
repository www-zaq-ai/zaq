defmodule Zaq.Engine.Extension.HandoverTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionLimits,
    ActionReceipt,
    ActionRequest,
    GatewayEnvelope,
    GatewayHello,
    HandoverPair,
    HealthResponse,
    ListActions,
    TlsRotation
  }

  alias Zaq.ExtensionGateway
  alias Zaq.ExtensionGateway.Certificates

  @timeout 3_000

  test "ignores current and duplicate rotation notices without replacing the candidate" do
    root = private_root!()
    on_exit(fn -> File.rm_rf!(root) end)

    old =
      start_peer!(Path.join(root, "a"),
        response: %HealthResponse{
          status: "ok",
          software_version: "old"
        }
      )

    publication = Certificates.generate!(root)
    Certificates.publish!(publication, old.settings)
    {:ok, action_supervisor} = Task.Supervisor.start_link()

    on_exit(fn ->
      if Process.alive?(action_supervisor), do: Supervisor.stop(action_supervisor)
    end)

    runtime =
      start_supervised!(
        {Extension,
         name: nil,
         settings: publication,
         reconnect_interval_ms: 100,
         action_supervisor: action_supervisor}
      )

    on_exit(fn -> if Process.alive?(runtime), do: GenServer.stop(runtime) end)
    old_gateway = old.gateway

    old_hello = await_hello(old)
    old_handler = old_hello.handler
    _initial_probe = await_probe(old, old_hello.handler)
    send_frame(old, :tls_rotation, %TlsRotation{credential_generation: old.generation})
    list_id = list(old)

    assert_receive {:gateway_action_reply, ^old_gateway, ^list_id,
                    %{sequence: sequence, outcome: {:listed, %{actions: [_ | _]}}}},
                   @timeout

    receipt(old, list_id, sequence)

    next = start_peer!(Path.join(root, "b"), response: :manual)
    next_gateway = next.gateway
    Certificates.publish!(publication, next.settings)

    rotation_id =
      send_frame(old, :tls_rotation, %TlsRotation{credential_generation: next.generation})

    offer = await_hello(next)
    assert offer.offer.replacement.predecessor_stream_id == old_hello.managed.stream_id
    assert offer.offer.replacement.credential_generation == next.generation

    probe = await_manual_probe(next, offer.handler)
    send_frame(old, :tls_rotation, %TlsRotation{credential_generation: next.generation})
    send_frame(old, :tls_rotation, %TlsRotation{credential_generation: Ecto.UUID.generate()})
    list_id = list(old)

    assert_receive {:gateway_action_reply, ^old_gateway, ^list_id,
                    %{sequence: sequence, outcome: {:listed, %{actions: [_ | _]}}}},
                   @timeout

    receipt(old, list_id, sequence)
    refute_receive {:gateway_client_hello, ^next_gateway, _, _, _}, 0
    refute_receive {:gateway_server_hello, ^next_gateway, _, _, _}, 0
    refute_receive {:gateway_control, ^old_gateway, ^old_handler, _, :handover_ready, _}, 0
    reply_health(next, probe, "next")

    ready_id = expect_control(old, old_hello.handler, :handover_ready, pair(old_hello, offer))
    assert is_binary(ready_id)
    assert Extension.snapshot(server: runtime).software_version == "old"
    refute rotation_id == ""
    assert Process.alive?(runtime)
  end

  test "cuts over, waits for old Action receipts, and closes the predecessor" do
    ctx = new_runtime!(poll_interval_ms: 1_000)
    candidate = start_candidate!(ctx, response: :manual)
    old_id = list(ctx.old)
    old_sequence = await_list(ctx.old, old_id, receipt?: false)

    pair = ready_candidate!(ctx, candidate, "next")
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)
    assert Extension.snapshot(server: ctx.runtime).software_version == "next"

    successor_id = list(candidate.peer)
    assert await_list(candidate.peer, successor_id)
    ExtensionGateway.respond(ctx.old.gateway, :manual)
    held_probe = await_manual_probe(ctx.old, ctx.old_hello.handler)
    send_frame(ctx.old, :handover_drained, pair)
    reply_health(ctx.old, held_probe, "old")
    next_probe = await_manual_probe(ctx.old, ctx.old_hello.handler)
    refute next_probe == held_probe
    old_gateway = ctx.old.gateway
    old_handler = ctx.old_hello.handler
    refute_receive {:gateway_control, ^old_gateway, ^old_handler, _, :handover_drained, ^pair}, 0
    receipt(ctx.old, old_id, old_sequence)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_drained, pair)
    successor_gateway = candidate.peer.gateway
    assert await_list(candidate.peer, list(candidate.peer))
    refute_receive {:gateway_action_reply, ^successor_gateway, ^old_id, _}, 0
    send_frame(ctx.old, :handover_close, pair)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_close_ack, pair)

    monitor = ctx.old_hello.monitor
    ExtensionGateway.stop(ctx.old.gateway)
    await_down(monitor, ctx.old_hello.handler)
    assert await_list(candidate.peer, list(candidate.peer))
    assert Extension.snapshot(server: ctx.runtime).software_version == "next"
  end

  test "accepts duplicate old-stream Commit, Drained, and Close" do
    ctx = new_runtime!()
    candidate = start_candidate!(ctx)
    pair = ready_candidate!(ctx, candidate, "next")
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)
    send_frame(ctx.old, :handover_commit, pair)
    send_frame(ctx.old, :handover_drained, pair)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_drained, pair)
    send_frame(ctx.old, :handover_drained, pair)
    send_frame(ctx.old, :handover_close, pair)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_close_ack, pair)
    send_frame(ctx.old, :handover_close, pair)
    sentinel = send_frame(ctx.old, :handover_close, pair, version: 2)
    assert_rejected(ctx.old, sentinel, :INVALID_ENVELOPE)
    refute_receive {:gateway_control, _, _, _, :handover_close_ack, _}, 0
    await_down(ctx.old_hello.monitor, ctx.old_hello.handler)
    assert await_list(candidate.peer, list(candidate.peer))
  end

  test "bounds control frames and rejects invalid metadata and transitions" do
    ctx = new_runtime!()
    exact_id = Ecto.UUID.generate()
    exact = padded_rotation(ctx.old.generation, 512, exact_id)
    assert byte_size(exact) == 512
    push_wire(ctx.old, exact)
    assert await_list(ctx.old, list(ctx.old))

    oversized_id = Ecto.UUID.generate()
    oversized = padded_rotation(ctx.old.generation, 513, oversized_id)
    assert byte_size(oversized) == 513
    push_wire(ctx.old, oversized)
    assert_rejected(ctx.old, oversized_id, :INVALID_ENVELOPE)
    await_down(ctx.old_hello.monitor, ctx.old_hello.handler)

    for {frame, options} <- [
          {%TlsRotation{credential_generation: ctx.old.generation}, [version: 2]},
          {%TlsRotation{credential_generation: ctx.old.generation}, [request_id: ""]},
          {%TlsRotation{credential_generation: "not-a-uuid"}, []}
        ] do
      isolated = new_runtime!()
      id = send_frame(isolated.old, :tls_rotation, frame, options)
      assert_rejected(isolated.old, id, :INVALID_ENVELOPE)
      await_down(isolated.old_hello.monitor, isolated.old_hello.handler)
    end

    premature = new_runtime!()

    premature_pair = %HandoverPair{
      predecessor_stream_id: premature.old_hello.managed.stream_id,
      successor_stream_id: Ecto.UUID.generate(),
      credential_generation: Ecto.UUID.generate()
    }

    id = send_frame(premature.old, :handover_commit, premature_pair)
    assert_rejected(premature.old, id, :INVALID_ENVELOPE)
    await_down(premature.old_hello.monitor, premature.old_hello.handler)

    wrong_pair_case = new_runtime!()
    candidate = start_candidate!(wrong_pair_case, response: :manual)
    actual_pair = ready_candidate!(wrong_pair_case, candidate, "candidate")
    wrong_pair = %{actual_pair | successor_stream_id: Ecto.UUID.generate()}
    id = send_frame(wrong_pair_case.old, :handover_commit, wrong_pair)
    assert_rejected(wrong_pair_case.old, id, :INVALID_ENVELOPE)
    await_down(wrong_pair_case.old_hello.monitor, wrong_pair_case.old_hello.handler)

    candidate_case = new_runtime!()
    candidate = start_candidate!(candidate_case, response: :manual)
    actual_pair = ready_candidate!(candidate_case, candidate, "candidate")
    id = send_frame(candidate.peer, :handover_commit, actual_pair)
    assert_rejected(candidate.peer, id, :INVALID_ENVELOPE)
    await_down(candidate.hello.monitor, candidate.hello.handler)
  end

  test "rejects Actions on candidate and draining streams" do
    ctx = new_runtime!()
    candidate = start_candidate!(ctx, response: :manual)
    ready_candidate!(ctx, candidate, "candidate")

    id =
      send_frame(candidate.peer, :action_request, %ActionRequest{
        timeout_ms: 5_000,
        operation: {:list, %ListActions{page_size: 1}}
      })

    assert_rejected(candidate.peer, id, :INVALID_ENVELOPE)
    await_down(candidate.hello.monitor, candidate.hello.handler)
    candidate_gateway = candidate.peer.gateway
    refute_receive {:gateway_action_reply, ^candidate_gateway, ^id, _}, 0

    ctx = new_runtime!()
    candidate = start_candidate!(ctx)
    pair = ready_candidate!(ctx, candidate, "next")
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)

    id =
      send_frame(ctx.old, :action_request, %ActionRequest{
        timeout_ms: 5_000,
        operation: {:list, %ListActions{page_size: 1}}
      })

    assert_rejected(ctx.old, id, :INVALID_ENVELOPE)
    await_down(ctx.old_hello.monitor, ctx.old_hello.handler)
    old_gateway = ctx.old.gateway
    refute_receive {:gateway_action_reply, ^old_gateway, ^id, _}, 0
    assert await_list(candidate.peer, list(candidate.peer))
  end

  test "retries a rejected replacement on the still-serving predecessor" do
    ctx = new_runtime!(reconnect_interval_ms: 1_000)
    target = start_peer!(Path.join(ctx.root, "c"))
    rejector = start_peer!(Path.join(ctx.root, "b"), managed: false)

    Certificates.publish!(ctx.publication, rejector.settings,
      credential_generation: target.generation
    )

    rotation_id =
      send_frame(ctx.old, :tls_rotation, %TlsRotation{credential_generation: target.generation})

    rejected = await_hello(rejector)
    rejector_gateway = rejector.gateway
    rejected_handler = rejected.handler
    rejected_hello_id = rejected.hello_id
    assert rejected.offer.replacement.credential_generation == target.generation

    assert_receive {:gateway_rejected_frame, ^rejector_gateway, ^rejected_handler,
                    ^rejected_hello_id, :INCOMPATIBLE_PROTOCOL},
                   3_000

    await_down(rejected.monitor, rejected_handler)

    Certificates.publish!(ctx.publication, target.settings)
    next = await_hello(target, 8_000)
    assert next.offer.replacement.predecessor_stream_id == ctx.old_hello.managed.stream_id
    assert next.offer.replacement.credential_generation == target.generation
    probe = await_automatic_probe(target, next.handler)
    if target.response == :manual, do: reply_health(target, probe, "next")
    pair = pair(ctx.old_hello, next)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_ready, pair, 8_000)
    assert await_list(ctx.old, list(ctx.old))
    assert Process.alive?(ctx.old_hello.handler)
    refute rotation_id == ""
  end

  test "predecessor loss cancels a rejected replacement retry before a fresh rotation" do
    ctx = new_runtime!(reconnect_interval_ms: 15_000)
    hook_id = install_handover_hook(ctx.runtime)
    target = start_peer!(Path.join(ctx.root, "c"))
    rejector = start_peer!(Path.join(ctx.root, "b"), managed: false)

    try do
      Certificates.publish!(ctx.publication, rejector.settings,
        credential_generation: target.generation
      )

      send_frame(ctx.old, :tls_rotation, %TlsRotation{credential_generation: target.generation})
      rejected = await_hello(rejector)
      rejector_gateway = rejector.gateway
      rejected_handler = rejected.handler
      rejected_hello_id = rejected.hello_id
      assert rejected.offer.replacement.credential_generation == target.generation

      assert_receive {:gateway_rejected_frame, ^rejector_gateway, ^rejected_handler,
                      ^rejected_hello_id, :INCOMPATIBLE_PROTOCOL},
                     3_000

      await_down(rejected.monitor, rejected_handler)
      assert_receive {:handover_retry_stage, ^hook_id}, 3_000

      Certificates.publish!(ctx.publication, target.settings)
      ExtensionGateway.stop(ctx.old.gateway)
      await_down(ctx.old_hello.monitor, ctx.old_hello.handler)
      assert_receive {:active_stream_disconnected, ^hook_id}, 3_000

      send(ctx.runtime, :connect)
      ordinary = await_hello(target, 8_000)
      assert is_nil(ordinary.offer.replacement)
      _probe = await_probe(target, ordinary.handler)
      assert await_list(target, list(target))

      fresh = start_peer!(Path.join(ctx.root, "d"))
      Certificates.publish!(ctx.publication, fresh.settings)
      send_frame(target, :tls_rotation, %TlsRotation{credential_generation: fresh.generation})

      replacement = await_hello(fresh, 8_000)
      assert replacement.offer.replacement.predecessor_stream_id == ordinary.managed.stream_id
      assert replacement.offer.replacement.credential_generation == fresh.generation
    after
      if Process.alive?(ctx.runtime), do: :sys.remove(ctx.runtime, hook_id)
    end
  end

  test "expires a stalled candidate probe and retries" do
    ctx = new_runtime!(probe_timeout_ms: 2_500, reconnect_interval_ms: 1_000)
    candidate = start_candidate!(ctx, response: :manual)
    first = candidate.hello
    await_manual_probe(candidate.peer, first.handler)
    await_down(first.monitor, first.handler, 8_000)
    assert await_list(ctx.old, list(ctx.old))
    retry = await_hello(candidate.peer, 8_000)
    refute retry.handler == first.handler
    probe = await_manual_probe(candidate.peer, retry.handler)
    reply_health(candidate.peer, probe, "retry")
    pair = pair(ctx.old_hello, retry)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_ready, pair)
  end

  test "expires replacement setup before the candidate probe timeout" do
    ctx = new_runtime!(probe_timeout_ms: 15_000, reconnect_interval_ms: 1_000)
    started = System.monotonic_time(:millisecond)
    candidate = start_candidate!(ctx, response: :manual)
    first = candidate.hello
    await_manual_probe(candidate.peer, first.handler)
    await_down(first.monitor, first.handler, 13_000)
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= 10_000
    assert await_list(ctx.old, list(ctx.old))
    retry = await_hello(candidate.peer, 8_000)
    refute retry.handler == first.handler
    probe = await_manual_probe(candidate.peer, retry.handler)
    reply_health(candidate.peer, probe, "retry")
    expect_control(ctx.old, ctx.old_hello.handler, :handover_ready, pair(ctx.old_hello, retry))
  end

  test "fails closed when Commit never arrives" do
    ctx = new_runtime!()

    candidate =
      start_candidate!(ctx,
        response: %HealthResponse{
          status: "ok",
          software_version: "next"
        }
      )

    ready_candidate!(ctx, candidate, "next")
    old_monitor = ctx.old_hello.monitor
    candidate_monitor = candidate.hello.monitor
    await_down(old_monitor, ctx.old_hello.handler, 13_000)
    await_down(candidate_monitor, candidate.hello.handler, 13_000)
    ordinary = await_hello(candidate.peer, 8_000)
    assert is_nil(ordinary.offer.replacement)
    refute ordinary.managed.stream_id == candidate.hello.managed.stream_id
    _probe = await_probe(candidate.peer, ordinary.handler)
    assert await_list(candidate.peer, list(candidate.peer))
    assert Extension.snapshot(server: ctx.runtime).software_version == "next"
  end

  test "fails closed when the predecessor is lost during setup" do
    ctx = new_runtime!()
    candidate = start_candidate!(ctx, response: :manual)
    old_monitor = ctx.old_hello.monitor
    candidate_monitor = candidate.hello.monitor
    _held_probe = await_manual_probe(candidate.peer, candidate.hello.handler)

    ExtensionGateway.respond(candidate.peer.gateway, %HealthResponse{
      status: "ok",
      software_version: "reconnected"
    })

    ExtensionGateway.stop(ctx.old.gateway)
    await_down(old_monitor, ctx.old_hello.handler)
    await_down(candidate_monitor, candidate.hello.handler)
    ordinary = await_hello(candidate.peer, 8_000)
    assert is_nil(ordinary.offer.replacement)
    assert ordinary.managed.stream_id != candidate.hello.managed.stream_id
    _probe = await_probe(candidate.peer, ordinary.handler)
    assert await_list(candidate.peer, list(candidate.peer))
    assert Extension.snapshot(server: ctx.runtime).software_version == "reconnected"
  end

  test "fails closed when the candidate is lost after Ready" do
    ctx = new_runtime!()
    candidate = start_candidate!(ctx, response: :manual)
    probe = await_manual_probe(candidate.peer, candidate.hello.handler)
    pair = pair(ctx.old_hello, candidate.hello)
    ready_started_at = System.monotonic_time(:millisecond)
    reply_health(candidate.peer, probe, "candidate")
    expect_control(ctx.old, ctx.old_hello.handler, :handover_ready, pair)
    old_monitor = ctx.old_hello.monitor
    candidate_monitor = candidate.hello.monitor
    Certificates.publish!(ctx.publication, ctx.old.settings)
    ExtensionGateway.stop(candidate.peer.gateway)
    await_down(candidate_monitor, candidate.hello.handler)
    remaining = 5_000 - (System.monotonic_time(:millisecond) - ready_started_at)
    assert remaining > 0
    await_down(old_monitor, ctx.old_hello.handler, remaining)
    assert System.monotonic_time(:millisecond) - ready_started_at < 5_000
    ordinary = await_hello(ctx.old, 8_000)
    assert is_nil(ordinary.offer.replacement)
    assert ordinary.managed.stream_id != ctx.old_hello.managed.stream_id
    _probe = await_probe(ctx.old, ordinary.handler)
    assert await_list(ctx.old, list(ctx.old))
    assert Extension.snapshot(server: ctx.runtime).software_version == "old"
  end

  test "fails closed when the successor is lost after Commit" do
    ctx = new_runtime!()
    candidate = start_candidate!(ctx)
    pair = ready_candidate!(ctx, candidate, "next")
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)
    old_monitor = ctx.old_hello.monitor
    candidate_monitor = candidate.hello.monitor
    Certificates.publish!(ctx.publication, ctx.old.settings)
    ExtensionGateway.stop(candidate.peer.gateway)
    await_down(candidate_monitor, candidate.hello.handler)
    await_down(old_monitor, ctx.old_hello.handler, 13_000)
    ordinary = await_hello(ctx.old, 8_000)
    assert is_nil(ordinary.offer.replacement)
    assert ordinary.managed.stream_id != ctx.old_hello.managed.stream_id
    _probe = await_probe(ctx.old, ordinary.handler)
    assert await_list(ctx.old, list(ctx.old))
    assert Extension.snapshot(server: ctx.runtime).software_version == "old"
  end

  @tag :integration
  @tag timeout: 165_000
  test "expires an incomplete drain without closing the successor" do
    ctx = new_runtime!(poll_interval_ms: 20_000)

    candidate =
      start_candidate!(ctx,
        response: %HealthResponse{
          status: "ok",
          software_version: "next"
        }
      )

    pair = ready_candidate!(ctx, candidate, "next")
    old_monitor = ctx.old_hello.monitor
    successor_monitor = candidate.hello.monitor
    committed_at = System.monotonic_time(:millisecond)
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)

    await_down(old_monitor, ctx.old_hello.handler, 145_000)
    assert System.monotonic_time(:millisecond) - committed_at >= 120_000
    assert Process.alive?(candidate.hello.handler)
    assert await_list(candidate.peer, list(candidate.peer))
    assert Extension.snapshot(server: ctx.runtime).software_version == "next"
    Process.demonitor(successor_monitor, [:flush])
  end

  test "drain expiration closes the predecessor while the successor continues serving" do
    ctx = new_runtime!()

    candidate =
      start_candidate!(ctx,
        response: %HealthResponse{
          status: "ok",
          software_version: "next"
        }
      )

    pair = ready_candidate!(ctx, candidate, "next")
    old_monitor = ctx.old_hello.monitor
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)

    token = :sys.get_state(ctx.runtime).rotation.token
    send(ctx.runtime, {:handover_deadline, token})
    await_down(old_monitor, ctx.old_hello.handler)

    assert await_list(candidate.peer, list(candidate.peer))

    assert %{status: :healthy, reason: nil, software_version: "next"} =
             Extension.snapshot(server: ctx.runtime)
  end

  @tag :integration
  @tag timeout: 165_000
  test "keeps the successor serving after the drain clock expires with the old peer gone" do
    ctx = new_runtime!(poll_interval_ms: 1_000, receipt_timeout_ms: 15_000)

    candidate =
      start_candidate!(ctx,
        response: %HealthResponse{
          status: "ok",
          software_version: "next"
        }
      )

    pair = ready_candidate!(ctx, candidate, "next")
    old_id = list(ctx.old)
    _old_sequence = await_list(ctx.old, old_id, receipt?: false)
    send_frame(ctx.old, :handover_commit, pair)
    expect_control(candidate.peer, candidate.hello.handler, :handover_cutover_ack, pair)
    cutover_at = System.monotonic_time(:millisecond)
    ExtensionGateway.respond(ctx.old.gateway, :manual)
    held_probe = await_manual_probe(ctx.old, ctx.old_hello.handler, 3_000)
    send_frame(ctx.old, :handover_drained, pair)
    reply_health(ctx.old, held_probe, "old")
    next_probe = await_manual_probe(ctx.old, ctx.old_hello.handler, 3_000)
    refute next_probe == held_probe
    old_monitor = ctx.old_hello.monitor
    ExtensionGateway.stop(ctx.old.gateway)
    await_down(old_monitor, ctx.old_hello.handler)

    await_successor_probe_after(candidate.peer, candidate.hello.handler, cutover_at, 145_000)
    assert System.monotonic_time(:millisecond) - cutover_at >= 120_000
    assert Process.alive?(candidate.hello.handler)
    assert await_list(candidate.peer, list(candidate.peer))
    assert Extension.snapshot(server: ctx.runtime).software_version == "next"
  end

  defp new_runtime!(opts \\ []) do
    root = private_root!()
    on_exit(fn -> File.rm_rf!(root) end)

    old_response =
      Keyword.get(opts, :old_response, %HealthResponse{
        status: "ok",
        software_version: "old"
      })

    old = start_peer!(Path.join(root, "a"), response: old_response)
    publication = Certificates.generate!(root)
    Certificates.publish!(publication, old.settings)
    {:ok, action_supervisor} = Task.Supervisor.start_link()

    on_exit(fn ->
      if Process.alive?(action_supervisor), do: Supervisor.stop(action_supervisor)
    end)

    runtime =
      start_supervised!(
        {Extension,
         name: nil,
         settings: publication,
         reconnect_interval_ms: Keyword.get(opts, :reconnect_interval_ms, 100),
         poll_interval_ms: Keyword.get(opts, :poll_interval_ms, 30_000),
         probe_timeout_ms: Keyword.get(opts, :probe_timeout_ms, 5_000),
         action_supervisor: action_supervisor},
        id: make_ref()
      )

    on_exit(fn ->
      if Process.alive?(runtime), do: GenServer.stop(runtime)
    end)

    old_hello = await_hello(old)
    _initial_probe = await_probe(old, old_hello.handler)

    %{
      root: root,
      old: old,
      old_hello: old_hello,
      publication: publication,
      action_supervisor: action_supervisor,
      runtime: runtime,
      opts: opts
    }
  end

  defp install_handover_hook(runtime) do
    owner = self()
    hook_id = make_ref()

    hook = fn hook_state, event, _process_state ->
      case event do
        {:noreply, %{rotation: %{stage: :retry}}} ->
          send(owner, {:handover_retry_stage, hook_id})
          hook_state

        {:noreply, %{phase: :disconnected, role: :active, rotation: nil}} ->
          send(owner, {:active_stream_disconnected, hook_id})
          hook_state

        _ ->
          hook_state
      end
    end

    :ok = :sys.install(runtime, {hook_id, hook, runtime})
    hook_id
  end

  defp start_candidate!(ctx, opts \\ []) do
    peer = start_peer!(Path.join(ctx.root, "b"), opts)
    Certificates.publish!(ctx.publication, peer.settings)
    send_frame(ctx.old, :tls_rotation, %TlsRotation{credential_generation: peer.generation})
    hello = await_hello(peer)
    %{peer: peer, hello: hello}
  end

  defp ready_candidate!(ctx, candidate, software_version) do
    probe =
      if candidate.peer.response == :manual do
        await_manual_probe(candidate.peer, candidate.hello.handler)
      else
        await_automatic_probe(candidate.peer, candidate.hello.handler)
      end

    if candidate.peer.response == :manual do
      reply_health(candidate.peer, probe, software_version)
    end

    pair = pair(ctx.old_hello, candidate.hello)
    expect_control(ctx.old, ctx.old_hello.handler, :handover_ready, pair)
    pair
  end

  defp await_manual_probe(peer, handler, timeout \\ @timeout),
    do: await_probe(peer, handler, timeout, manual?: true)

  defp await_automatic_probe(peer, handler, timeout \\ @timeout),
    do: await_probe(peer, handler, timeout, manual?: false)

  defp start_peer!(directory, opts \\ []) do
    settings = ExtensionGateway.certificates!(directory)
    response = Keyword.get(opts, :response, {:ok, "ok"})

    gateway =
      ExtensionGateway.start!(directory,
        notify: Keyword.get(opts, :notify, {:handover, self()}),
        response: response,
        managed: Keyword.get(opts, :managed, true),
        hello: Keyword.get(opts, :hello, default_hello())
      )

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    generation = manifest_generation(settings)
    %{gateway: gateway, settings: settings, generation: generation, response: response}
  end

  defp default_hello do
    {:hello,
     %GatewayHello{
       selected_version: 1,
       capabilities: ["health.v1", "actions.v1"],
       max_envelope_bytes: 262_144,
       action_limits: %ActionLimits{
         max_concurrent: 2,
         max_unreceipted_replies: 8,
         max_unreceipted_bytes: 1_048_576,
         max_timeout_ms: 5_000,
         max_json_depth: 32,
         max_reply_envelope_bytes: 262_144,
         receipt_timeout_ms: 15_000
       }
     }}
  end

  defp manifest_generation(shared_root: directory) do
    directory
    |> Path.join("current/manifest")
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("credential_generation")
  end

  defp push_wire(peer, envelope) do
    ExtensionGateway.push_wire(peer.gateway, <<0, byte_size(envelope)::32, envelope::binary>>)
  end

  defp padded_rotation(generation, size, id) do
    padding =
      Enum.find(0..1_000, fn length ->
        rotation = %TlsRotation{
          credential_generation: generation,
          __unknown_fields__: [{99, 2, String.duplicate("p", length)}]
        }

        envelope = %GatewayEnvelope{
          request_id: id,
          protocol_version: 1,
          payload: {:tls_rotation, rotation}
        }

        byte_size(GatewayEnvelope.encode(envelope)) == size
      end)

    if is_nil(padding), do: raise("could not encode control frame to #{size} bytes")

    %TlsRotation{
      credential_generation: generation,
      __unknown_fields__: [{99, 2, String.duplicate("p", padding)}]
    }
    |> then(
      &%GatewayEnvelope{
        request_id: id,
        protocol_version: 1,
        payload: {:tls_rotation, &1}
      }
    )
    |> GatewayEnvelope.encode()
  end

  defp list(peer) do
    send_frame(peer, :action_request, %ActionRequest{
      timeout_ms: 5_000,
      operation: {:list, %ListActions{page_size: 1}}
    })
  end

  defp await_list(peer, id, opts \\ []) do
    gateway = peer.gateway

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: sequence, outcome: {:listed, %{actions: [_ | _]}}}},
                   @timeout

    if Keyword.get(opts, :receipt?, true) do
      receipt(peer, id, sequence)
    end

    sequence
  end

  defp receipt(peer, id, sequence) do
    send_frame(peer, :action_receipt, %ActionReceipt{sequence: sequence}, request_id: id)
  end

  defp send_frame(peer, kind, payload, opts \\ []) do
    id = Keyword.get(opts, :request_id, Ecto.UUID.generate())

    ExtensionGateway.push(peer.gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: Keyword.get(opts, :version, 1),
      payload: {kind, payload}
    })

    id
  end

  defp reply_health(peer, probe_id, version) do
    ExtensionGateway.push(peer.gateway, %GatewayEnvelope{
      request_id: probe_id,
      protocol_version: 1,
      payload: {:health_response, %HealthResponse{status: "ok", software_version: version}}
    })
  end

  defp await_hello(peer, timeout \\ @timeout) do
    gateway = peer.gateway
    assert_receive {:gateway_client_hello, ^gateway, handler, hello_id, offer}, timeout
    assert_receive {:gateway_server_hello, ^gateway, ^handler, ^hello_id, server_hello}, timeout
    monitor = Process.monitor(handler)
    on_exit(fn -> Process.demonitor(monitor, [:flush]) end)

    %{
      handler: handler,
      monitor: monitor,
      hello_id: hello_id,
      offer: offer,
      managed: server_hello.managed_tls
    }
  end

  defp await_probe(peer, handler, timeout \\ @timeout, opts \\ []) do
    await_probe_event(peer, handler, timeout, opts).id
  end

  defp await_probe_event(peer, handler, timeout, opts \\ []) do
    gateway = peer.gateway

    case Keyword.get(opts, :manual?) do
      true ->
        assert_receive {:gateway_probe, ^gateway, ^handler, probe_id, received_at, true}, timeout
        %{id: probe_id, received_at: received_at, manual?: true}

      false ->
        assert_receive {:gateway_probe, ^gateway, ^handler, probe_id, received_at, false}, timeout
        %{id: probe_id, received_at: received_at, manual?: false}

      nil ->
        assert_receive {:gateway_probe, ^gateway, ^handler, probe_id, received_at, manual?},
                       timeout

        %{id: probe_id, received_at: received_at, manual?: manual?}
    end
  end

  defp expect_control(peer, handler, kind, pair, timeout \\ @timeout) do
    gateway = peer.gateway
    assert_receive {:gateway_control, ^gateway, ^handler, id, ^kind, actual}, timeout
    assert id != ""
    assert actual == pair
    id
  end

  defp pair(old, next) do
    %HandoverPair{
      predecessor_stream_id: old.managed.stream_id,
      successor_stream_id: next.managed.stream_id,
      credential_generation: next.managed.credential_generation
    }
  end

  defp assert_rejected(peer, id, code, timeout \\ @timeout) do
    gateway = peer.gateway
    assert_receive {:gateway_rejected_frame, ^gateway, _handler, ^id, ^code}, timeout
  end

  defp await_down(monitor, pid, timeout \\ @timeout) do
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, timeout
  end

  defp await_successor_probe_after(peer, handler, started_at, timeout) do
    threshold = started_at + 120_000
    deadline = System.monotonic_time(:millisecond) + timeout
    await_successor_probe_after_loop(peer, handler, threshold, deadline)
  end

  defp await_successor_probe_after_loop(peer, handler, threshold, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    probe = await_probe_event(peer, handler, remaining, manual?: false)

    if probe.received_at >= threshold do
      probe
    else
      await_successor_probe_after_loop(peer, handler, threshold, deadline)
    end
  end

  defp private_root! do
    path = Path.join(System.tmp_dir!(), "zh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    File.chmod!(path, 0o700)
    path
  end
end
