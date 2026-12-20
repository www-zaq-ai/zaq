defmodule Mix.Tasks.Storage.UpgradeMountsTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Storage.UpgradeMounts

  @offline ["--offline", "--writers-stopped", "--backup-confirmed"]

  test "missing operational confirmations refuse before boot or database work" do
    assert_raise Mix.Error, ~r/offline.*writers-stopped.*backup-confirmed/, fn ->
      UpgradeMounts.run([])
    end
  end

  test "destructive execution requires the exact reviewed fingerprint" do
    assert_raise Mix.Error, ~r/--expect/, fn -> UpgradeMounts.run(@offline ++ ["--apply"]) end

    assert_raise Mix.Error, ~r/--expect/, fn ->
      UpgradeMounts.run(@offline ++ ["--apply", "--expect", "wrong"])
    end
  end

  test "normal live application invocation cannot execute or preview the cutover" do
    assert_raise Mix.Error, ~r/ZAQ application is running/, fn -> UpgradeMounts.run(@offline) end
  end

  @tag timeout: 120_000
  test "a fresh maintenance BEAM previews with Repo only and never starts the ZAQ application" do
    {output, status} =
      System.cmd("mix", ["storage.upgrade_mounts" | @offline],
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "Repo-only maintenance"
    assert output =~ "Snapshot fingerprint:"
    assert output =~ "Preview only"
  end
end
