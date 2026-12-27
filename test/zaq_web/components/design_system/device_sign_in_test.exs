defmodule ZaqWeb.Components.DesignSystem.DeviceSignInTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Phoenix.LiveViewTest

  alias Jido.Chat.WhatsApp.Pairing
  alias ZaqWeb.Components.DesignSystem.DeviceSignIn

  test "verification URL has an adjacent safe new-tab button and escaped code" do
    html =
      render_component(&DeviceSignIn.device_sign_in/1,
        id: "device",
        attempt: %{
          status: "pending",
          verification_uri: "https://auth.openai.com/codex/device",
          user_code: "ABCD-<EFGH>",
          expires_at: ~U[2026-10-09 12:15:00Z]
        }
      )

    assert html =~ "https://auth.openai.com/codex/device"
    assert html =~ "Open in new tab"
    assert html =~ ~s(target="_blank")
    assert html =~ ~s(rel="noopener noreferrer")
    assert html =~ "ABCD-&lt;EFGH&gt;"
    refute html =~ "ABCD-<EFGH>"
    assert html =~ "12:15 UTC"
  end

  test "terminal states omit codes and provide explicit recovery guidance" do
    for status <- ["expired", "denied", "failed", "interrupted"] do
      html =
        render_component(&DeviceSignIn.device_sign_in/1, id: "device", attempt: %{status: status})

      assert html =~ "Start a new device sign-in"
      refute html =~ "Sign-in code"
      refute html =~ "target="
    end
  end

  test "initializing state exposes no instructions and remains in progress" do
    attempt = %{
      status: "initializing",
      user_code: "PRIVATE_CODE",
      verification_uri: "https://private.example.test"
    }

    html = render_component(&DeviceSignIn.device_sign_in/1, id: "device", attempt: attempt)
    assert html =~ "Starting sign-in"
    refute html =~ "PRIVATE_CODE"
    refute html =~ "private.example.test"
    assert DeviceSignIn.in_progress?(attempt)
    assert DeviceSignIn.in_progress?(%{status: "pending"})
    refute DeviceSignIn.in_progress?(nil)
    refute DeviceSignIn.in_progress?(%{status: "cancelled"})
  end

  test "active state confirms completion without pending-flow content" do
    html =
      render_component(&DeviceSignIn.device_sign_in/1,
        id: "device",
        attempt: %{status: "active"}
      )

    assert html =~ ~s(id="device")
    assert html =~ "Device sign-in completed. Your credential is connected."
    refute html =~ "Sign-in code"
    refute html =~ "Open in new tab"
    refute html =~ "target="
    refute html =~ "Start a new device sign-in"
  end

  test "unavailable observation has restart guidance without old provider instructions" do
    html =
      render_component(&DeviceSignIn.device_sign_in/1,
        id: "device",
        attempt: %{status: "unavailable", user_code: "OLD_CODE"}
      )

    assert html =~ "This sign-in is no longer available. Start again."
    refute html =~ "OLD_CODE"
    refute html =~ "Open in new tab"
    refute DeviceSignIn.in_progress?(%{status: "unavailable"})
  end

  test "only a valid QR challenge renders a local image" do
    value = "sample pairing material"
    challenge = Pairing.authentication_presentation(%{phase: :pairing, qr: value}, nil)
    html = render_presentation(challenge)
    assert html =~ "data:image/png;base64,iVBOR"
    refute html =~ value

    for invalid <- ["", String.duplicate("x", 2049), nil] do
      html = render_presentation(put_in(challenge.challenge.value, invalid))
      assert html =~ "Unable to display"
      refute html =~ "data:image"
    end

    expired = Pairing.authentication_presentation(%{phase: :expired, summary: "Expired"}, nil)
    html = render_presentation(expired)
    assert html =~ "Expired"
    assert html =~ "Try again"
    refute html =~ "data:image"
  end

  property "QR data stays hidden outside the challenge phase" do
    check all(
            value <- string(:alphanumeric, min_length: 16, max_length: 64),
            phase <- member_of([:ready, :pending, :failed, :authenticated, :saved])
          ) do
      html =
        render_presentation(%{
          phase: phase,
          challenge: %{type: :qr, value: value, expires_at: nil},
          account: %{external_id: "+15550100123"}
        })

      refute html =~ value
      refute html =~ "data:image"
    end
  end

  test "confirmation identifies the account and distinguishes saved from connected" do
    identity = %{phone_number: "+15550100123", display_name: "Support"}

    presentation =
      Pairing.authentication_presentation(%{phase: :confirm, identity: identity}, nil)

    html = render_presentation(presentation, on_action: "confirm_account")
    assert html =~ identity.phone_number
    assert html =~ identity.display_name
    assert html =~ "Confirm account"
    assert html =~ ~s(phx-click="confirm_account")

    for runtime_pending <- [true, false] do
      receipt = %{id: 42, runtime_pending: runtime_pending}
      saved = Pairing.authentication_presentation(%{phase: :saved, saved: receipt}, nil)
      html = render_presentation(saved)
      assert html =~ "Account saved."
      assert html =~ "Waiting for WhatsApp" == runtime_pending
      refute html =~ "Connected"
    end
  end

  defp render_presentation(presentation, attrs \\ []) do
    render_component(
      &DeviceSignIn.device_sign_in/1,
      Keyword.merge([id: "setup", attempt: presentation, provider_name: "WhatsApp"], attrs)
    )
  end
end
