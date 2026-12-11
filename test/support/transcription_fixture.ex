defmodule Zaq.TestSupport.TranscriptionFixture do
  @moduledoc false

  alias Zaq.Channels.DiskBridge
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Repo
  alias Zaq.Storage.VolumeConfig
  alias Zaq.System
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  defmodule LocalRouter do
    @moduledoc false
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        current_node_fn: fn -> node() end,
        node_list_fn: fn -> [] end
      })
    end
  end

  def disk_record!(content \\ <<0, 0, 0, 20, "ftypM4A ", 255, 0>>, name \\ "note.m4a") do
    directory = "transcription-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), directory)
    File.mkdir_p!(root)
    File.write!(Path.join(root, name), content)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)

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

    {:ok, %{record: record}} =
      DiskBridge.get_file(config, %{"file_id" => "audio/#{name}"}, context)

    {record, context}
  end

  def configure!(handler, test_pid, selection \\ {"openai", "whisper-1"}) do
    {provider, model} = selection
    {_pid, endpoint} = OpenAIStub.start!(handler, test_pid)

    credential =
      SystemConfigFixtures.ai_credential_fixture(%{
        provider: provider,
        endpoint: endpoint,
        api_key: "test-transcription-key"
      })

    {:ok, _} =
      System.save_transcription_model_config(%{credential_id: credential.id, model: model})

    credential
  end
end
