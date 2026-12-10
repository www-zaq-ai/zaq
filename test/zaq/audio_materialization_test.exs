defmodule Zaq.AudioMaterializationTest do
  use Zaq.DataCase, async: true

  import ExUnit.CaptureLog

  alias Jido.Chat.Telegram.Adapter
  alias Zaq.Channels.{DiskBridge, JidoChatBridge}
  alias Zaq.Contracts.Record
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Materialization
  alias Zaq.Storage.VolumeConfig
  alias Zaq.TestSupport.OpenAIStub

  defmodule LocalRouter do
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        current_node_fn: fn -> node() end,
        node_list_fn: fn -> [] end
      })
    end
  end

  test "native Telegram voice Record redeems through the real adapter after authorization" do
    audio = <<"OggS", 0, 2, 255, 0>>

    {_pid, endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          case conn.request_path do
            "/bottest-audio-token/getFile" ->
              {200,
               %{
                 ok: true,
                 result: %{file_id: "voice-id", file_path: "voice/file.oga", file_size: 8}
               }}

            "/file/bottest-audio-token/voice/file.oga" ->
              {200, audio}
          end
        end,
        self()
      )

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Voice #{Ecto.UUID.generate()}",
        provider: "telegram",
        kind: "retrieval",
        enabled: true,
        url: String.trim_trailing(endpoint, "/v1"),
        token: "test-audio-token"
      })
      |> Repo.insert!()

    assert {:ok, incoming} =
             Adapter.transform_incoming(%{
               "message" => %{
                 "message_id" => 17,
                 "date" => 1_700_000_000,
                 "chat" => %{"id" => 42, "type" => "private"},
                 "from" => %{"id" => 9, "first_name" => "Audio"},
                 "voice" => %{
                   "file_id" => "voice-id",
                   "file_unique_id" => "unique-voice-id",
                   "mime_type" => "audio/ogg",
                   "duration" => 1,
                   "file_size" => byte_size(audio)
                 }
               }
             })

    assert [record] =
             JidoChatBridge.to_internal(incoming, %{provider: :telegram, id: config.id}).attachments

    assert %Record{kind: :file, mime_type: "audio/ogg", content: nil} = record
    assert record.name == "attachment-1"

    for actor <- [nil, %{id: "other"}] do
      assert {:error, _} =
               Materialization.materialize(record.materialization_handle, %{
                 actor: actor,
                 node_router: LocalRouter
               })
    end

    refute_received {:openai_request, _, _, _, _}

    logs =
      capture_log(fn ->
        assert {:ok, %{record: materialized}} =
                 Materialization.materialize(record.materialization_handle, %{
                   actor: %{id: "9"},
                   node_router: LocalRouter
                 })

        assert materialized.content == audio
        assert materialized.mime_type == "audio/ogg"
        assert materialized.name == record.name
        assert materialized.size == byte_size(audio)
        assert materialized.materialization_handle == nil
      end)

    refute logs =~ "test-audio-token"
    refute logs =~ "/file/bot"

    assert {:error, _} =
             Materialization.materialize(record.materialization_handle <> "tampered", %{})

    config |> Ecto.Changeset.change(enabled: false) |> Repo.update!()

    assert {:error, _} =
             Materialization.materialize(record.materialization_handle, %{
               actor: %{id: "9"},
               node_router: LocalRouter
             })
  end

  test "unindexed Disk M4A preserves its representation and rejects absent identity" do
    directory = "audio-#{Ecto.UUID.generate()}"
    base = VolumeConfig.base_path()
    root = Path.join(base, directory)
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    audio = <<0, 0, 0, 20, "ftypM4A ", 255, 0>>
    File.write!(Path.join(root, "note.m4a"), audio)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: directory,
        provider: "disk",
        kind: "data_source",
        enabled: true,
        settings: %{"volumes" => [%{"name" => "audio", "path" => directory}]}
      })
      |> Repo.insert!()

    context = %{skip_permissions: true, node_router: LocalRouter}

    assert {:ok, %{record: record}} =
             DiskBridge.get_file(config, %{"file_id" => "audio/note.m4a"}, context)

    assert record.name == "note.m4a"
    assert record.mime_type in ["audio/mp4", "audio/x-m4a"]

    assert {:error, _} =
             Materialization.materialize(record.materialization_handle, %{
               node_router: LocalRouter
             })

    assert {:ok, %{record: bytes}} =
             Materialization.materialize(record.materialization_handle, context)

    assert bytes.attributes["encoding"] == "base64"
    assert Base.decode64!(bytes.content) == audio
  end
end
