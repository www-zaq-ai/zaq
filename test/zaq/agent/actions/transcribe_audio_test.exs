defmodule Zaq.Agent.Actions.TranscribeAudioTest do
  use Zaq.DataCase, async: true, group: :system_model_config
  use ExUnitProperties

  alias Zaq.Agent.Actions.TranscribeAudio
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Workflows.Action
  alias Zaq.TestSupport.TranscriptionFixture

  test "validated Jido execution materializes Disk M4A and sends real multipart transcription" do
    TranscriptionFixture.configure!(
      fn _conn, _body -> {200, %{text: "Please help me"}} end,
      self()
    )

    {record, context} = TranscriptionFixture.disk_record!()

    assert :ok = Action.validate(TranscribeAudio)

    assert {:ok, %{text: "Please help me"}} =
             Jido.Exec.run(TranscribeAudio, %{record: record}, context)

    assert_received {:openai_request, "POST", "/v1/audio/transcriptions", "", body}
    assert body =~ "whisper-1"
    assert body =~ "ftypM4A"
    refute body =~ "temperature"
    refute body =~ "top_p"
  end

  test "missing config, denied access and invalid handles fail before provider HTTP" do
    {record, context} = TranscriptionFixture.disk_record!()
    assert {:error, error} = TranscribeAudio.run(%{record: record}, context)
    assert Exception.message(error) == "transcription_model_not_configured"

    TranscriptionFixture.configure!(fn _, _ -> raise "must not infer" end, self())

    for denied <- [Map.delete(context, :skip_permissions), %{actor: %{id: "other"}}] do
      assert {:error, _} = TranscribeAudio.run(%{record: record}, denied)
    end

    invalid = %{record | materialization_handle: "arbitrary-path"}
    assert {:error, _} = TranscribeAudio.run(%{record: invalid}, context)
    refute_received {:openai_request, _, _, _, _}
  end

  test "empty and disguised audio fail before inference" do
    TranscriptionFixture.configure!(fn _, _ -> raise "must not infer" end, self())

    for {bytes, name} <- [{"", "empty.m4a"}, {"not audio", "fake.m4a"}, {"hello", "note.txt"}] do
      {record, context} = TranscriptionFixture.disk_record!(bytes, name)
      assert {:error, _} = TranscribeAudio.run(%{record: record}, context)
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "Telegram OGG follows the same Action and provider encoding" do
    audio = <<"OggS", 0, 2, 255, 0>>

    credential =
      TranscriptionFixture.configure!(
        fn conn, _ ->
          case conn.request_path do
            "/botaudio-test/getFile" ->
              {200, %{ok: true, result: %{file_id: "voice", file_path: "voice.oga"}}}

            "/file/botaudio-test/voice.oga" ->
              {200, audio}

            "/v1/audio/transcriptions" ->
              {200, %{text: "Voice note"}}
          end
        end,
        self()
      )

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Telegram #{Ecto.UUID.generate()}",
        provider: "telegram",
        kind: "retrieval",
        enabled: true,
        url: String.trim_trailing(credential.endpoint, "/v1"),
        token: "audio-test"
      })
      |> Repo.insert!()

    incoming = %Jido.Chat.Incoming{
      external_room_id: "42",
      external_message_id: "17",
      author: %Jido.Chat.Author{user_id: "9", user_name: "Audio"},
      media: [
        %Jido.Chat.Media{
          kind: :audio,
          media_type: "audio/ogg",
          url: "voice",
          size_bytes: byte_size(audio)
        }
      ]
    }

    [record] =
      JidoChatBridge.to_internal(incoming, %{provider: :telegram, id: config.id}).attachments

    context = %{actor: %{id: "9"}, node_router: TranscriptionFixture.LocalRouter}
    assert {:ok, %{text: "Voice note"}} = TranscribeAudio.run(%{record: record}, context)
    assert_received {:openai_request, "POST", "/v1/audio/transcriptions", "", body}
    assert body =~ "OggS"
  end

  test "oversized decoded audio is rejected before inference" do
    TranscriptionFixture.configure!(fn _, _ -> raise "must not infer" end, self())

    {record, context} =
      TranscriptionFixture.disk_record!(:binary.copy(<<0>>, 25 * 1024 * 1024 + 1))

    assert {:error, error} = TranscribeAudio.run(%{record: record}, context)
    assert Exception.message(error) == "transcription_audio_invalid"
    refute_received {:openai_request, _, _, _, _}
  end

  test "Jido cancellation terminates an in-flight transcription without a transcript" do
    owner = self()

    TranscriptionFixture.configure!(
      fn _, _ ->
        send(owner, {:transcription_waiting, self()})

        receive do
          :release -> {200, %{text: "Too late"}}
        end
      end,
      self()
    )

    {record, context} = TranscriptionFixture.disk_record!()
    execution = Jido.Exec.run_async(TranscribeAudio, %{record: record}, context)
    assert_receive {:transcription_waiting, provider}, 5_000
    on_exit(fn -> send(provider, :release) end)
    assert :ok = Jido.Exec.cancel(execution)
    monitor = Process.monitor(execution.pid)
    assert_receive {:DOWN, ^monitor, :process, _, _}
    refute_received {:action_async_result, _, {:ok, _}}
    send(provider, :release)
  end

  test "a provider that does not respond exhausts the HTTP deadline" do
    owner = self()

    TranscriptionFixture.configure!(
      fn _, _ ->
        send(owner, {:waiting_provider, self()})

        receive do
          :release -> {200, %{text: "Late transcript"}}
        end
      end,
      self()
    )

    {record, context} = TranscriptionFixture.disk_record!()

    context =
      Map.put(context, :transcription_deadline, System.monotonic_time(:millisecond) + 1_000)

    assert {:error, error} = TranscribeAudio.run(%{record: record}, context)
    assert_receive {:waiting_provider, provider}
    send(provider, :release)
    assert Exception.message(error) == "transcription_timeout"
  end

  test "provider failures, empty transcript and elapsed deadline remain bounded errors" do
    {record, context} = TranscriptionFixture.disk_record!()

    for {status, response, expected} <- [
          {401, %{error: %{message: "PRIVATE-provider-detail"}},
           "transcription_authentication_failed"},
          {500, %{error: %{message: "PRIVATE-provider-detail"}}, "transcription_request_failed"},
          {200, %{text: "  "}, "transcription_response_invalid"}
        ] do
      TranscriptionFixture.configure!(fn _, _ -> {status, response} end, self())
      assert {:error, error} = TranscribeAudio.run(%{record: record}, context)
      assert Exception.message(error) == expected
      refute inspect(error) =~ "PRIVATE"
    end

    assert {:error, error} =
             TranscribeAudio.run(
               %{record: record},
               Map.put(context, :transcription_deadline, System.monotonic_time(:millisecond) - 1)
             )

    assert Exception.message(error) == "transcription_timeout"
  end

  property "an arbitrary filesystem string is never a canonical audio Record" do
    check all(path <- string(:printable, max_length: 100)) do
      assert {:error, _} = TranscribeAudio.run(%{record: path}, %{})
    end
  end
end
