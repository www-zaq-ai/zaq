defmodule Zaq.Storage.MountUpgrade.RunConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Repo
  alias Zaq.Storage.MountUpgrade.{Report, Run}

  test "concurrent retries keep one immutable run and one Engine intent without delivering" do
    Sandbox.unboxed_run(Repo, fn ->
      assert {:error, :not_found} = Run.fetch(skip_permissions: true)

      {:ok, report} =
        Report.build(%{
          entries: [],
          mounts: [],
          configs: [],
          roots: [],
          paths: [],
          classification: %{trees: [], bound_entry_ids: [], orphan_ids: [Ecto.UUID.generate()]},
          storage_grants: [],
          indexed: %{
            documents: [],
            grants: [],
            unresolved: [],
            preserved_document_ids: [],
            source_fingerprint: String.duplicate("a", 64)
          }
        })

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          ids =
            Repo.all(
              from r in Run,
                where: r.producer_key == ^Report.producer_key(),
                select: r.admin_report_id
            )

          Repo.delete_all(from r in Run, where: r.producer_key == ^Report.producer_key())
          Repo.delete_all(from r in AdminReport, where: r.id in ^ids)
        end)
      end)

      results =
        for _runner <- 1..4 do
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn -> Run.record(report, skip_permissions: true) end)
          end)
        end
        |> Enum.map(&Task.await(&1, 15_000))

      assert Enum.all?(results, &match?({:ok, %Run{}}, &1))

      assert length(
               Enum.uniq(Enum.map(results, fn {:ok, run} -> {run.id, run.admin_report_id} end))
             ) == 1

      {:ok, run} = hd(results)
      assert Repo.get!(AdminReport, run.admin_report_id).body == report.body

      assert Repo.aggregate(
               from(r in Run, where: r.producer_key == ^Report.producer_key()),
               :count
             ) == 1

      assert Repo.aggregate(
               from(l in NotificationLog, where: l.admin_report_id == ^run.admin_report_id),
               :count
             ) == 0
    end)
  end
end
