defmodule Zaq.Ingestion.TemporaryMaterializationStoreSyncTest do
  use ExUnit.Case, async: false

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.TemporaryMaterializationStore

  @tag :tmp_dir
  test "removes the allocated scratch directory when staging fails", %{tmp_dir: tmp_dir} do
    previous_tmpdir = System.get_env("TMPDIR")

    on_exit(fn ->
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")
    end)

    System.put_env("TMPDIR", Path.expand(tmp_dir))
    base_path = Path.join(tmp_dir, "zaq_temporary_materializations")
    record = %Record{id: "write-failure", kind: :file}
    extension = "." <> String.duplicate("x", 4096)

    assert {:error, :enametoolong} =
             TemporaryMaterializationStore.with_original(
               record,
               "# staged content",
               extension,
               fn _ -> flunk("converter must not run when staging fails") end
             )

    assert File.ls!(base_path) == []
  end
end
