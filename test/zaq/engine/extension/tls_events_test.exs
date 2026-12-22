defmodule Zaq.Engine.Extension.TLSEventsTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.TLSEvents

  test "TLS alert records the disconnect and preserves the handler state" do
    alert_seen = :atomics.new(1, [])

    assert :atomics.get(alert_seen, 1) == 0

    returned_state =
      TLSEvents.disconnect(%{reason: {:tls_alert, :bad_certificate}}, alert_seen)

    assert returned_state === alert_seen
    assert :atomics.get(alert_seen, 1) == 1
  end
end
