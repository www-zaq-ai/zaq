defmodule Zaq.TestSupport.WorkflowReview do
  @moduledoc false

  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Execution

  def decide(reference, approval, decision, reviewer) do
    with {:ok, execution} <- Execution.resolve(reference) do
      Workflows.control_run(execution, request(approval.id, decision), reviewer)
    end
  end

  defp request(id, {:approve, decision}),
    do: %{action: "run.approve", approval_id: id, decision: decision}

  defp request(id, {:reject, reason}),
    do: %{action: "run.reject", approval_id: id, reason: reason}
end
