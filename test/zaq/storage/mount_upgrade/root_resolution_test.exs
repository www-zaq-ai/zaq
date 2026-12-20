defmodule Zaq.Storage.MountUpgrade.RootResolutionTest do
  use Zaq.DataCase, async: true

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Storage.{EntryCatalog, FileExplorer, Mount}
  alias Zaq.Storage.MountUpgrade.Classifier
  alias Zaq.Storage.VolumeConfig

  setup do
    root = Path.join(System.tmp_dir!(), "upgrade-root-#{Ecto.UUID.generate()}")
    File.mkdir_p!(Path.join(root, "actual"))
    File.ln_s!(Path.join(root, "actual"), Path.join(root, "alias"))
    File.ln_s!("loop", Path.join(root, "loop"))
    File.write!(Path.join(root, "file.txt"), "not a directory")
    on_exit(fn -> File.rm_rf!(root) end)

    opts = [
      storage_config: [
        base_path: root,
        volumes: %{
          "docs" => Path.join(root, "actual"),
          "alias" => Path.join(root, "alias"),
          "file" => Path.join(root, "file.txt"),
          "loop" => Path.join(root, "loop"),
          "missing" => Path.join(root, "missing")
        }
      ]
    ]

    %{root: root, opts: opts}
  end

  test "read-only physical root resolution reuses aliases without registering or adopting catalog identities",
       %{opts: opts, root: root} do
    {:ok, legacy} = EntryCatalog.ensure("docs", "report.md", :file)
    before_count = Repo.aggregate(Mount, :count)
    assert {:ok, physical} = FileExplorer.resolve_root("docs", opts)
    assert {:ok, ^physical} = FileExplorer.resolve_root("alias", opts)
    assert File.stat!(physical).inode == File.stat!(Path.join(root, "actual")).inode
    assert Repo.aggregate(Mount, :count) == before_count
    assert EntryCatalog.by_id(legacy.id).mount_id == nil
  end

  test "unavailable or invalid roots return the same owner errors without mount writes", %{
    opts: opts
  } do
    before_count = Repo.aggregate(Mount, :count)

    for {volume, reason} <- [
          {"", :invalid_volume},
          {"unknown", :unknown_volume},
          {"file", :not_a_directory},
          {"missing", :enoent},
          {"loop", :eloop}
        ] do
      assert {:error, ^reason} = FileExplorer.resolve_root(volume, opts)
    end

    assert Repo.aggregate(Mount, :count) == before_count
  end

  test "persisted disabled configs still supply root evidence, including aliases and contradictions",
       %{root: root} do
    volume = "upgrade-#{Ecto.UUID.generate()}"
    File.mkdir_p!(Path.join(root, "other"))

    configs =
      for {path, enabled} <- [{"actual", true}, {"alias", false}] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          name: "#{path}-#{Ecto.UUID.generate()}",
          provider: "disk",
          kind: "data_source",
          enabled: enabled,
          settings: %{"volumes" => [%{"name" => volume, "path" => path}]}
        })
        |> Repo.insert!()
      end

    {:ok, _} = EntryCatalog.ensure(volume, "folder/report.md", :file)
    entries = Repo.all(from e in EntryCatalog, where: e.volume == ^volume)
    before_count = Repo.aggregate(Mount, :count)

    input = %{
      entries: entries,
      mounts: [],
      orphan_ids: [],
      roots: root_candidates(configs, volume, root)
    }

    assert {:ok, %{trees: [classified]}} = Classifier.classify(input)
    assert classified.status == :unambiguous

    [enabled, disabled] = configs

    disabled =
      disabled
      |> ChannelConfig.changeset(%{
        settings: %{"volumes" => [%{"name" => volume, "path" => "other"}]}
      })
      |> Repo.update!()

    refute disabled.enabled
    input = %{input | roots: root_candidates([enabled, disabled], volume, root)}
    assert {:ok, %{trees: [classified]}} = Classifier.classify(input)
    assert classified.reason == :multiple_roots
    assert classified.status == :ambiguous
    assert Repo.aggregate(Mount, :count) == before_count

    assert Enum.all?(
             Repo.all(from e in EntryCatalog, where: e.volume == ^volume),
             &is_nil(&1.mount_id)
           )
  end

  defp root_candidates(configs, volume, base) do
    Enum.map(configs, fn config ->
      {:ok, opts} =
        VolumeConfig.opts_for_channel_config(config, storage_config: [base_path: base])

      {:ok, physical} = FileExplorer.resolve_root(volume, opts)
      %{volume: volume, config_id: config.id, root_path: physical, error: nil}
    end)
  end
end
