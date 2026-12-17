defmodule Zaq.Ingestion.RecordSourceSyncTest do
  use Zaq.DataCase, async: false

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.TemporaryMaterializationStore

  test "failed converter staging never runs the converter callback" do
    error_tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "record_source_write_error_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(error_tmp_dir)
    File.write!(Path.join(error_tmp_dir, "zaq_temporary_materializations"), "not a directory")

    previous_tmpdir = System.get_env("TMPDIR")
    System.put_env("TMPDIR", error_tmp_dir)

    on_exit(fn ->
      if previous_tmpdir,
        do: System.put_env("TMPDIR", previous_tmpdir),
        else: System.delete_env("TMPDIR")

      File.rm_rf!(error_tmp_dir)
    end)

    record = %Record{id: "markdown", kind: :file}

    assert {:error, :enotdir} =
             TemporaryMaterializationStore.with_original(record, "markdown", ".md", fn _ ->
               flunk("converter must not run when staging fails")
             end)
  end
end
