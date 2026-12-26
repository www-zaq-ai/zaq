defmodule Zaq.Repo.Migrations.SeedDefaultChatEligibility do
  use Ecto.Migration

  @source Path.expand("../../workflows/default_chat_response_eligibility.json", __DIR__)
  @external_resource @source
  @definition File.read!(@source) |> Jason.decode!()
  @id "7f8e22fa-5d52-44e1-bc85-2efc40867832"
  @owner "incoming_routing_default"

  def up do
    execute(fn ->
      %{rows: [[_]]} =
        repo().query!(
          """
          INSERT INTO workflows
            (id, name, nodes, edges, status, settings, locked, managed_by, inserted_at, updated_at)
          VALUES ($1, $2, $3::jsonb, $4::jsonb, 'active', '{}', true, $5, NOW(), NOW())
          ON CONFLICT (id) DO UPDATE SET locked = true
            WHERE workflows.managed_by = EXCLUDED.managed_by
              AND workflows.status = EXCLUDED.status
              AND workflows.nodes = EXCLUDED.nodes AND workflows.edges = EXCLUDED.edges
          RETURNING id
          """,
          [dump_id(), @definition["name"], @definition["nodes"], @definition["edges"], @owner]
        )

      repo().query!(
        """
        INSERT INTO routing_workflow_references (rule_id, workflow_id) VALUES (NULL, $1)
        ON CONFLICT (rule_id, workflow_id) DO NOTHING
        """,
        [dump_id()]
      )
    end)
  end

  def down do
    execute(fn ->
      repo().query!("LOCK TABLE incoming_message_routing_rules IN SHARE MODE")

      repo().query!("""
      DO $$
      BEGIN
        IF EXISTS (
          SELECT 1 FROM incoming_message_routing_rules
          WHERE condition_mode <> 'legacy' OR condition_workflow_id IS NOT NULL
        ) THEN
          RAISE EXCEPTION 'Cannot remove default chat eligibility while authored routing rules exist';
        END IF;
      END
      $$;
      """)

      repo().query!(
        """
        DELETE FROM routing_workflow_references WHERE rule_id IS NULL AND workflow_id = $1
        """,
        [dump_id()]
      )

      %{num_rows: 1} =
        repo().query!(
          """
          DELETE FROM workflows w WHERE w.id = $1 AND w.managed_by = $2
            AND NOT EXISTS (SELECT 1 FROM workflow_runs run WHERE run.workflow_id = w.id)
            AND NOT EXISTS (
              SELECT 1 FROM workflow_audit_entries audit WHERE audit.workflow_id = w.id
            )
          """,
          [dump_id(), @owner]
        )
    end)
  end

  defp dump_id, do: Ecto.UUID.dump!(@id)
end
