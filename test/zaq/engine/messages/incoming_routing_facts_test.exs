defmodule Zaq.Engine.Messages.IncomingRoutingFactsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.Incoming

  property "text presence uses only current content and preserves nonblank content" do
    check all(
            content <- one_of([constant(nil), string(:printable), member_of(["", "\t \n", " "])])
          ) do
      attachment = %Record{id: "audio", kind: :file, mime_type: "audio/ogg"}

      message =
        incoming(%{
          content: content,
          attachments: [attachment],
          metadata: %{"quoted_text" => "quoted", "caption" => "metadata"}
        })

      expected = is_binary(content) and String.trim(content) != ""
      assert Incoming.routing_fact_types()["has_text"] == :boolean

      assert %{"has_text" => ^expected, "has_attachments" => true} =
               Incoming.routing_facts(message)

      assert message.content == if(expected, do: content, else: "")
      refute Map.has_key?(Incoming.routing_facts(message), "content")
    end
  end

  property "only canonical routing evidence supplies boolean message facts" do
    check all(value <- one_of([boolean(), constant(nil), string(:printable), integer()])) do
      incoming =
        incoming(%{
          routing_context: %{
            "conversation_type" => :room,
            "chat_evidence" => %{
              "explicit_bot_mention" => value,
              "adapter_reported_mention" => false,
              "untrusted_field" => "ignored"
            }
          },
          metadata: %{"explicit_bot_mention" => true, "is_dm" => true},
          is_dm: true
        })

      facts = Incoming.routing_facts(incoming)
      assert facts["conversation_type"] == "room"
      assert facts["explicit_bot_mention"] == if(is_boolean(value), do: value, else: nil)
      assert facts["adapter_reported_mention"] == false
      assert facts["is_dm"] == nil
      refute Map.has_key?(facts, "untrusted_field")
    end
  end

  test "projects mixed attachment metadata without including content or handles" do
    incoming =
      incoming(%{
        attachments: [
          %Record{id: "image", kind: :file, mime_type: "Image/PNG", content: "private"},
          %Record{id: "same-type", kind: :file, mime_type: "image/png"},
          %Record{id: "audio", kind: :file, attributes: %{"media_kind" => "audio"}},
          %Record{id: "unknown", kind: :file, mime_type: "unknown"}
        ]
      })

    facts = Incoming.routing_facts(incoming)
    assert facts["has_attachments"]
    assert facts["attachment_mime_types"] == ["image/png"]
    assert facts["attachment_media_categories"] == ["audio", "image"]

    assert %{
             "has_attachments" => false,
             "attachment_mime_types" => [],
             "attachment_media_categories" => []
           } = Incoming.routing_facts(incoming(%{}))
  end

  defp incoming(attrs) do
    Incoming.new(
      Map.merge(%{content: "message", channel_id: "room", provider: :mattermost}, attrs)
    )
  end
end
