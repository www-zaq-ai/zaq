defmodule Zaq.Engine.Conversations.MessageDeliveryPresentationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Conversations.{Message, MessageDelivery}

  @observed_at "2026-01-01T00:00:00Z"

  test "presents missing connector configuration as a bounded failure" do
    assert presentation("missing_configuration", nil) == %{
             state: :failed,
             reason: "The connector was unavailable before sending.",
             provider_code: nil,
             observed_at: @observed_at
           }
  end

  test "presents unsupported adapters as a bounded failure" do
    assert presentation("unsupported_provider", nil) == %{
             state: :failed,
             reason: "No supported delivery adapter was available.",
             provider_code: nil,
             observed_at: @observed_at
           }
  end

  property "unrecognized historical failure reasons stay generic" do
    check all(suffix <- StreamData.string(:alphanumeric, min_length: 1, max_length: 40)) do
      assert presentation("legacy-provider-" <> suffix, 503) == %{
               state: :failed,
               reason: "The delivery attempt failed.",
               provider_code: 503,
               observed_at: @observed_at
             }
    end
  end

  defp presentation(reason_code, provider_code) do
    message = %Message{
      metadata: %{
        "delivery_observation" => %{
          "outcome" => "failed",
          "reason_code" => reason_code,
          "provider_code" => provider_code,
          "observed_at" => @observed_at
        }
      }
    }

    MessageDelivery.presentation(message)
  end
end
