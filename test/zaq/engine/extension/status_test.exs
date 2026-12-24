defmodule Zaq.Engine.Extension.StatusTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.{ActionSession, Health}
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{ActionReply, ZaqEnvelope}

  test "OTP status omits queued settings replies on both streams" do
    secret = "queued-decrypted-setting"
    runtime = start_supervised!({Extension, name: nil, settings: []})

    :sys.replace_state(runtime, fn state ->
      state = %{state | actions: queued_reply(secret), writing: true}
      %{state | alternate: %{state | role: :draining}}
    end)

    status = inspect(:sys.get_status(runtime))
    assert status =~ "queued_replies: 1"
    refute status =~ secret
  end

  property "diagnostics depend on operational state, independent of payload contents" do
    check all(payload <- term()) do
      assert diagnostics(payload) == diagnostics("different payload")
    end
  end

  defp diagnostics(payload) do
    active = stream(:active, payload)

    Extension.format_status(%{
      state: Map.put(active, :alternate, stream(:draining, payload)),
      message: {:unexpected_message, payload},
      reason: {:unexpected_error, payload},
      log: [{:in, {:outbound_frame, payload}}]
    })
  end

  defp stream(role, payload) do
    %{
      phase: :ready,
      role: role,
      health: %Health{status: :healthy, reason: payload, software_version: payload},
      actions: queued_reply(payload),
      enrollment: %{request: payload},
      licensing: nil,
      opts: [secret: payload]
    }
  end

  defp queued_reply(payload) do
    result = %ActionReply{outcome: {:result_json, payload}}
    frame = %ZaqEnvelope{payload: {:action_reply, result}}
    %ActionSession{replies: %{1 => %{frame: frame}}}
  end
end
