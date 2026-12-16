defmodule Zaq.Ingestion.EventsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Ingestion.Events

  test "build_processing_event without options still creates a confidential event" do
    request = %{content: "# Private notes", format: "markdown"}

    assert %Zaq.Event{
             request: ^request,
             actor: nil,
             next_hop: %Zaq.EventHop{destination: :ingestion, type: :sync}
           } = event = Events.build_processing_event(:chunk_content, request)

    assert event.opts[:action] == :chunk_content
    assert event.opts[:confidential] === true
  end

  property "processing events keep request payloads out of trusted envelope metadata" do
    check all(
            text <- StreamData.string(:alphanumeric, min_length: 1),
            user_id <- StreamData.integer(1..1_000_000),
            max_runs: 20
          ) do
      actor = %{user_id: user_id}

      for {action, request} <- [
            {:chunk_content,
             %{content: text, format: "markdown", confidential: false, actor: %{user_id: 0}}},
            {:generate_embeddings, %{texts: [text], confidential: false, actor: %{user_id: 0}}},
            {:store_embedded_chunks,
             %{markdown: text, items: [], confidential: false, actor: %{user_id: 0}}}
          ] do
        assert %Zaq.Event{
                 request: ^request,
                 actor: ^actor,
                 next_hop: %Zaq.EventHop{destination: :ingestion, type: :sync}
               } = event = Events.build_processing_event(action, request, actor: actor)

        assert event.opts[:action] == action
        assert event.opts[:confidential] === true
      end
    end
  end
end
