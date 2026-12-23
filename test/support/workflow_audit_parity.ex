defmodule Zaq.TestSupport.WorkflowAuditParity do
  @moduledoc false

  import ExUnit.Assertions

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History

  def audit_configurations do
    for mode <- [:persisted, :ephemeral], destination <- [:inherit, :database, :none] do
      case destination do
        :inherit -> [mode: mode]
        explicit -> [mode: mode, audit_destination: explicit]
      end
    end
  end

  def assert_audit_retention(run, opts) do
    mode = Keyword.fetch!(opts, :mode)
    inherited = if mode == :persisted, do: :database, else: :none
    destination = Keyword.get(opts, :audit_destination, inherited)
    assert run.audit_destination == to_string(destination), "audit options: #{inspect(opts)}"

    case mode do
      :persisted ->
        assert %{status: status} = Workflows.get_run!(run.id)
        assert status == run.status
        logs = run.id |> Workflows.list_step_runs() |> Enum.flat_map(&(&1.logs || []))
        assert Enum.empty?(logs) == (destination == :none), "audit options: #{inspect(opts)}"
        assert {:error, :audit_not_found} = History.workflow_id(run.id)

      :ephemeral ->
        assert nil == Workflows.get_run(run.id)
        assert [] == Workflows.list_step_runs(run.id)
        assert {:error, :execution_expired} = Workflows.resume_run(run)
        assert_independent_history(run, destination)
    end
  end

  defp assert_independent_history(run, :none) do
    assert {:error, :audit_not_found} = History.workflow_id(run.id)
  end

  defp assert_independent_history(run, :database) do
    entries = History.list(run.id, run.workflow_id)
    assert Enum.map(entries, & &1.sequence) == Enum.to_list(1..length(entries)//1)

    changes = Enum.flat_map(entries, & &1.changes)
    run_changes = Enum.filter(changes, &match?(%{"kind" => "run"}, &1))
    assert %{"status" => "pending"} = List.first(run_changes)
    assert List.last(run_changes)["status"] == run.status
    assert Enum.any?(changes, &match?(%{"kind" => "step", "logs" => [_ | _]}, &1))
  end
end
