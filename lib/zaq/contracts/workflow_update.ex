defmodule Zaq.Contracts.WorkflowUpdate do
  @moduledoc "Input and output schemas shared by the workflow update Actions."

  def input_schema do
    Zoi.object(%{
      workflow_id: Zoi.string(),
      expected_revision: Zoi.string(),
      updates: Zoi.map(Zoi.string(), Zoi.any())
    })
  end

  def output_schema do
    Zoi.object(%{workflow: Zoi.map(Zoi.string(), Zoi.any())})
  end
end
