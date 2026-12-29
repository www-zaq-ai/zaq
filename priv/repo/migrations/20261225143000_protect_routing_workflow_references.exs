defmodule Zaq.Repo.Migrations.ProtectRoutingWorkflowReferences do
  use Ecto.Migration

  def up, do: replace_rule_constraint("RESTRICT")
  def down, do: replace_rule_constraint("CASCADE")

  defp replace_rule_constraint(on_delete) do
    execute("""
    ALTER TABLE routing_workflow_references
      DROP CONSTRAINT routing_workflow_references_rule_id_fkey,
      ADD CONSTRAINT routing_workflow_references_rule_id_fkey
        FOREIGN KEY (rule_id) REFERENCES incoming_message_routing_rules (id) ON DELETE #{on_delete}
    """)
  end
end
