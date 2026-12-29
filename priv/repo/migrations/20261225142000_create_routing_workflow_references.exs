defmodule Zaq.Repo.Migrations.CreateRoutingWorkflowReferences do
  use Ecto.Migration

  def change do
    create table(:routing_workflow_references, primary_key: false) do
      add :rule_id, references(:incoming_message_routing_rules, on_delete: :delete_all)

      add :workflow_id, references(:workflows, type: :binary_id, on_delete: :restrict),
        null: false
    end

    create unique_index(:routing_workflow_references, [:rule_id, :workflow_id],
             nulls_distinct: false
           )

    create index(:routing_workflow_references, [:workflow_id])

    execute(
      "SELECT 1",
      """
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM routing_workflow_references) THEN
          RAISE EXCEPTION 'Cannot downgrade while routing owns workflow references';
        END IF;
      END
      $$;
      """
    )
  end
end
