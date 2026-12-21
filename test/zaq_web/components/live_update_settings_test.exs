defmodule ZaqWeb.Components.LiveUpdateSettingsTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Zaq.ConnectorConfig.LiveUpdates
  alias ZaqWeb.Components.LiveUpdateSettings

  test "embedded fields leave the section heading and disclosure to their parent" do
    html =
      render_component(&LiveUpdateSettings.fields/1,
        id: "embedded-updates",
        policy: LiveUpdates.defaults(),
        embedded: true
      )

    refute html =~ "<details"
    refute html =~ "<summary"
    assert html =~ "live_updates[enabled]"
    assert html =~ "live_updates[min_interval_ms]"
  end

  test "fields explain throttling, expose exactly three triggers, and never create a form or save button" do
    html =
      render_component(&LiveUpdateSettings.fields/1,
        id: "stream-settings",
        policy: LiveUpdates.defaults()
      )

    assert html =~
             "When off, selected events can trigger updates without a minimum time interval."

    assert html =~ "Answer and reasoning text still use internal batching."
    assert html =~ "Progress/status messages are unaffected"
    assert html =~ "aria-describedby=\"stream-settings-frequency-help\""

    document = LazyHTML.from_fragment(html)

    assert Enum.empty?(
             LazyHTML.query(document, ~s|input:not([type="hidden"]):not([phx-no-unused-field])|)
           )

    for trigger <- ~w(stream_delta reasoning tool_call) do
      assert html =~ "live_updates[triggers][#{trigger}]"
    end

    refute html =~ "live_updates[triggers][status]"
    refute html =~ "<form"
    refute html =~ "Save streamed updates"
    refute html =~ "buffer"
  end

  test "omitted disabled child controls retain draft preferences and invalid intervals remain errors" do
    draft =
      LiveUpdateSettings.merge_params(LiveUpdates.defaults(), %{
        "min_interval_ms" => "350",
        "triggers" => %{"tool_call" => "false"}
      })

    draft = LiveUpdateSettings.merge_params(draft, %{"enabled" => "false"})
    assert draft["min_interval_ms"] == "350"
    assert draft["triggers"]["tool_call"] == "false"
    assert LiveUpdateSettings.errors(draft) == %{}

    assert %{"min_interval_ms" => "must be a positive integer"} =
             LiveUpdateSettings.errors(Map.put(draft, "min_interval_ms", "0"))
  end

  test "unavailable settings render an error rather than editable defaults" do
    html =
      render_component(&LiveUpdateSettings.fields/1,
        id: "unavailable",
        load_error: "Unable to load streamed-update settings"
      )

    assert html =~ "Unable to load streamed-update settings"
    refute html =~ "name=\"live_updates[enabled]\""
  end

  test "malformed submitted triggers remain validation errors and can be corrected" do
    draft = LiveUpdateSettings.merge_params(LiveUpdates.defaults(), %{"triggers" => "invalid"})
    assert %{"triggers" => "must be a map"} = LiveUpdateSettings.errors(draft)

    assert render_component(&LiveUpdateSettings.fields/1,
             id: "invalid",
             policy: draft,
             errors: LiveUpdateSettings.errors(draft)
           ) =~ "must be a map"

    corrected = LiveUpdateSettings.merge_params(draft, %{"triggers" => %{"tool_call" => "false"}})
    assert LiveUpdateSettings.errors(corrected) == %{}
  end
end
