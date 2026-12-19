defmodule Zaq.Storage.MountTest do
  use Zaq.DataCase, async: true

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Storage.Mount

  setup do
    %{root: Path.join(System.tmp_dir!(), "mount-#{Ecto.UUID.generate()}")}
  end

  test "normalizes a trusted absolute root and reuses its persisted identity", %{root: root} do
    assert {:ok, first} = Mount.ensure(Path.join(root, "nested/.."))
    assert {:ok, repeated} = Mount.ensure(root <> "/")
    assert first.id == repeated.id
    assert first.root_path == root
    assert Repo.aggregate(Mount, :count) == 1
  end

  test "different roots never share a mount identity", %{root: root} do
    assert {:ok, first} = Mount.ensure(Path.join(root, "first"))
    assert {:ok, second} = Mount.ensure(Path.join(root, "second"))
    refute first.id == second.id
  end

  test "rejects missing, relative and invalid root descriptors" do
    for invalid <- [nil, "", "relative/root", ".", "/invalid\0root", 42] do
      assert {:error, :invalid_storage_root} = Mount.ensure(invalid)
    end

    assert Repo.aggregate(Mount, :count) == 0
  end

  test "direct changesets reject a root containing a NUL byte" do
    changeset = Mount.changeset(%Mount{}, %{root_path: "/invalid\0root"})
    refute changeset.valid?
    assert "must be an absolute Storage root" in errors_on(changeset).root_path
    assert Repo.aggregate(Mount, :count) == 0
  end

  test "a root cannot be reassigned through its changeset", %{root: root} do
    {:ok, mount} = Mount.ensure(root)

    assert {:error, changeset} =
             mount |> Mount.changeset(%{root_path: root <> "-other"}) |> Repo.update()

    assert "cannot change an existing mount" in errors_on(changeset).root_path
    assert Repo.get!(Mount, mount.id).root_path == root
  end

  test "direct changesets cannot create another namespace for an equivalent root", %{root: root} do
    {:ok, mount} = Mount.ensure(root)

    assert {:error, changeset} =
             %Mount{}
             |> Mount.changeset(%{root_path: Path.join(root, "nested/..")})
             |> Repo.insert()

    assert "has already been taken" in errors_on(changeset).root_path
    assert {:ok, unchanged} = mount |> Mount.changeset(%{root_path: root <> "/"}) |> Repo.update()
    assert unchanged.id == mount.id
    assert unchanged.root_path == root
  end

  test "concurrent discovery returns one persisted mount", %{root: root} do
    owner = self()

    tasks =
      for _ <- 1..4 do
        Task.async(fn ->
          receive do
            :discover -> Mount.ensure(root)
          end
        end)
      end

    for task <- tasks do
      Sandbox.allow(Repo, owner, task.pid)
      send(task.pid, :discover)
    end

    ids =
      Enum.map(tasks, fn task ->
        {:ok, mount} = Task.await(task)
        mount.id
      end)

    assert length(Enum.uniq(ids)) == 1
    assert Repo.aggregate(Mount, :count) == 1
  end
end
