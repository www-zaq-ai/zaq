defmodule Zaq.Storage.CatalogConnectionTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Repo
  alias Zaq.Storage.{EntryCatalog, Mount}

  test "catalog discovery works both outside and inside a caller transaction" do
    Sandbox.unboxed_run(Repo, fn ->
      volume = "catalog-connection-#{Ecto.UUID.generate()}"
      root = Path.join(System.tmp_dir!(), volume)

      try do
        refute Repo.in_transaction?()
        {:ok, mount} = Mount.ensure(root)
        assert {:ok, mounted} = EntryCatalog.ensure(mount, volume, "folder/report.md", :file)
        assert {:ok, legacy} = EntryCatalog.ensure(volume, "folder/report.md", :file)
        assert mounted.mount_id == mount.id
        assert legacy.mount_id == nil

        assert {:ok, _other} =
                 Repo.transaction(fn ->
                   assert {:ok, _entry} =
                            EntryCatalog.ensure(mount, volume, "folder/another.md", :file)
                 end)

        assert EntryCatalog.by_id(mount, mounted.id).id == mounted.id
        assert EntryCatalog.get_active(volume, "folder/report.md").id == legacy.id
      after
        Repo.delete_all(from e in EntryCatalog, where: e.volume == ^volume)
        Repo.delete_all(from m in Mount, where: m.root_path == ^root)
      end
    end)
  end
end
