defmodule Zaq.Agent.AnonymousTranscriptionTest do
  use Zaq.DataCase, async: false

  import Zaq.SystemConfigFixtures

  alias Zaq.Agent.Actions.TranscribeAudio
  alias Zaq.TestSupport.{OpenAIStub, TranscriptionFixture}

  test "explicit anonymous transcription suppresses an ambient OpenAI key" do
    previous = Application.fetch_env(:req_llm, :openai_api_key)
    Application.put_env(:req_llm, :openai_api_key, "ambient-transcription-test-key")

    on_exit(fn ->
      case previous do
        {:ok, key} -> Application.put_env(:req_llm, :openai_api_key, key)
        :error -> Application.delete_env(:req_llm, :openai_api_key)
      end
    end)

    owner = self()

    {_pid, endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          send(owner, {:authorization, Plug.Conn.get_req_header(conn, "authorization")})
          {200, %{text: "Voice note"}}
        end,
        owner
      )

    credential =
      ai_credential_fixture(%{provider: "openai", endpoint: endpoint, auth_kind: "none"})

    assert {:ok, _} =
             Zaq.System.save_transcription_model_config(%{
               credential_id: credential.id,
               model: "whisper-1"
             })

    {record, context} = TranscriptionFixture.disk_record!()

    assert {:ok, %{text: "Voice note"}} =
             Jido.Exec.run(TranscribeAudio, %{record: record}, context)

    assert_received {:openai_request, "POST", "/v1/audio/transcriptions", "", _body}
    assert_received {:authorization, []}

    assert {:ok, %{text: "Voice note"}} =
             ReqLLM.transcribe("openai:whisper-1", {:binary, "OggS", "audio/ogg"},
               base_url: endpoint
             )

    assert_received {:authorization, ["Bearer ambient-transcription-test-key"]}
  end
end
