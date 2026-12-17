defmodule Zaq.Agent.TranscriptionFlowIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Agent.Actions.TranscribeAudio
  alias Zaq.Agent.{Executor, Factory}
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Storage
  alias Zaq.TestSupport.{IntegrationAgent, OpenAIStub, ToolCallingLLMStub, TranscriptionFixture}

  test "enabled agent resolves its attached Record and calls the shared transcription Action" do
    {record, _context} = TranscriptionFixture.disk_record!()
    {:ok, record} = Provenance.seal(record)
    {:ok, person} = People.create_person(%{full_name: "Audio reader #{Ecto.UUID.generate()}"})

    {:ok, _} =
      Storage.grant_document_access(record.id, %{person_id: person.id, access_rights: ["read"]})

    chat =
      ToolCallingLLMStub.handler(
        routes: [
          %{
            match: fn _ -> true end,
            tool: "transcribe_audio",
            arguments: fn message ->
              [_, attachments] = String.split(message, "Attachments:\n", parts: 2)

              [metadata] =
                attachments |> String.split("\n\n[Input context:") |> hd() |> Jason.decode!()

              %{record: metadata}
            end
          }
        ],
        final_response: fn %{tool_result: result} -> "Heard: #{Jason.encode!(result)}" end
      )

    credential =
      TranscriptionFixture.configure!(
        fn conn, body ->
          if conn.request_path == "/v1/audio/transcriptions",
            do: {200, %{text: "Help me with this"}},
            else: chat.(conn, body)
        end,
        self()
      )

    scope = "transcription-flow-#{Ecto.UUID.generate()}"

    agent =
      IntegrationAgent.create!(credential.endpoint, scope, "Transcribe the attachment", [
        "general.transcribe_audio"
      ])

    assert {:ok, [TranscribeAudio]} = Registry.resolve_modules(["general.transcribe_audio"])

    incoming = %Incoming{
      content: "Transcribe my voice note",
      channel_id: scope,
      provider: :web,
      person: person,
      attachments: [record]
    }

    outgoing = Executor.run(incoming, agent_id: to_string(agent.id), scope: scope)
    assert_received {:llm_tool_call, "transcribe_audio", _}
    assert_received {:llm_tool_result, "transcribe_audio", result}
    assert result == %{"ok" => true, "result" => %{"text" => "Help me with this"}}
    assert outgoing.body == "Heard: #{Jason.encode!(result)}"
    assert outgoing.metadata.error == false
    refute_received {:llm_stub_error, _}
  end

  test "registration does not enable transcription implicitly" do
    scope = "disabled-transcription-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!("http://127.0.0.1:1/v1", scope, "No tools", [])
    assert {:ok, config} = Factory.runtime_config(agent)
    refute TranscribeAudio in config.tools
  end

  test "transcription above the default tool timeout still reaches the agent" do
    {record, _context} = TranscriptionFixture.disk_record!()
    {:ok, record} = Provenance.seal(record)
    {:ok, person} = People.create_person(%{full_name: "Patient reader #{Ecto.UUID.generate()}"})

    {:ok, _} =
      Storage.grant_document_access(record.id, %{person_id: person.id, access_rights: ["read"]})

    chat =
      ToolCallingLLMStub.handler(
        routes: [
          %{
            match: fn _ -> true end,
            tool: "transcribe_audio",
            arguments: fn _ -> %{record: record} end
          }
        ],
        final_response: fn %{tool_result: result} -> "Heard: #{Jason.encode!(result)}" end
      )

    credential =
      TranscriptionFixture.configure!(
        fn conn, body ->
          if conn.request_path == "/v1/audio/transcriptions" do
            # Provider latency must exceed the real 15-second agent-tool cutoff.
            receive do
            after
              16_000 -> {200, %{text: "The delayed voice note"}}
            end
          else
            chat.(conn, body)
          end
        end,
        self()
      )

    scope = "slow-transcription-#{Ecto.UUID.generate()}"

    agent =
      IntegrationAgent.create!(credential.endpoint, scope, "Transcribe the attachment", [
        "general.transcribe_audio"
      ])

    incoming = %Incoming{
      content: "Transcribe this audio",
      channel_id: scope,
      provider: :web,
      person: person,
      attachments: [record]
    }

    outgoing = Executor.run(incoming, agent_id: to_string(agent.id), scope: scope)
    assert_received {:llm_tool_result, "transcribe_audio", result}
    assert result == %{"ok" => true, "result" => %{"text" => "The delayed voice note"}}
    assert outgoing.body == "Heard: #{Jason.encode!(result)}"
    assert outgoing.metadata.error == false
    refute_received {:llm_stub_error, _}
  end
end
