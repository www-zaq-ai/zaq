defmodule Zaq.Storage.MountUpgrade.ExecutorNoopTest do
  use Zaq.DataCase, async: false

  alias Zaq.Storage.MountUpgrade.Executor

  test "an empty catalog records a no-warning cutover without requiring publication" do
    opts = [skip_permissions: true, offline: true, writers_stopped: true, backup_confirmed: true]

    assert {:ok, preview} = Executor.preview(opts)
    assert preview.counts["affected_entry_count"] == 0
    assert preview.counts["indexed_document_count"] == 0
    assert {:ok, result} = Executor.execute(preview.fingerprint, opts)
    assert result.publication == :not_required
    assert result.run.admin_report_id == nil
    assert {:ok, :not_required} = Executor.publish_saved(skip_permissions: true)
  end
end
