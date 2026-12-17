defmodule Zaq.Ingestion.DocumentConversionSyncTest do
  use ExUnit.Case, async: false

  alias Zaq.Ingestion.DocumentConversion

  test "translates a staging error into a document conversion failure" do
    error_tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "document_conversion_write_error_#{System.unique_integer([:positive])}"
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

    input = %{
      bytes: "# Report",
      extension: ".md",
      image_mode: :none,
      source: %{record_id: "report", name: "report.md", mime_type: "text/markdown"}
    }

    assert {:error, :document_conversion_failed} =
             DocumentConversion.convert_prepared(input, %{})
  end
end
