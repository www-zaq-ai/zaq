defmodule Zaq.Repo.Migrations.OrderIncomingMessageRoutingRules do
  use Ecto.Migration

  @table :incoming_message_routing_rules
  @scope ~w(person_id channel_config_id retrieval_channel_id topic_id)a

  def change do
    alter table(@table) do
      add :condition_mode, :string, null: false, default: "legacy"
      add :condition_workflow_id, references(:workflows, type: :binary_id, on_delete: :restrict)
      add :position, :integer
    end

    create constraint(@table, :incoming_routing_condition_shape,
             check: """
             (condition_mode = 'legacy' AND position IS NULL) OR
             (condition_mode = 'always' AND position IS NULL AND condition_workflow_id IS NULL) OR
             (condition_mode = 'workflow' AND position IS NOT NULL AND position > 0
                AND condition_workflow_id IS NOT NULL)
             """
           )

    create unique_index(@table, @scope ++ [:position],
             name: :incoming_routing_scope_position_index,
             nulls_distinct: false
           )

    create index(@table, [:condition_workflow_id], where: "condition_workflow_id IS NOT NULL")

    for {name, columns, predicate} <- legacy_indexes() do
      drop unique_index(@table, columns, name: name, where: predicate)
    end

    execute(
      "SELECT 1",
      """
      DO $$
      BEGIN
        IF EXISTS (
          SELECT 1 FROM incoming_message_routing_rules
          WHERE condition_mode <> 'legacy' OR condition_workflow_id IS NOT NULL
        ) THEN
          RAISE EXCEPTION 'Cannot downgrade incoming routing with workflow or custom rules';
        END IF;
      END
      $$;
      """
    )
  end

  defp legacy_indexes do
    [
      {:incoming_message_routing_rules_one_global_index, ["(true)"],
       "person_id IS NULL AND channel_config_id IS NULL AND retrieval_channel_id IS NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_provider_index, [:channel_config_id],
       "person_id IS NULL AND channel_config_id IS NOT NULL AND retrieval_channel_id IS NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_channel_index, [:retrieval_channel_id],
       "person_id IS NULL AND retrieval_channel_id IS NOT NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_topic_index, [:channel_config_id, :topic_id],
       "person_id IS NULL AND channel_config_id IS NOT NULL AND retrieval_channel_id IS NULL AND topic_id IS NOT NULL"},
      {:incoming_message_routing_rules_one_person_global_index, [:person_id],
       "person_id IS NOT NULL AND channel_config_id IS NULL AND retrieval_channel_id IS NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_person_provider_index,
       [:person_id, :channel_config_id],
       "person_id IS NOT NULL AND channel_config_id IS NOT NULL AND retrieval_channel_id IS NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_person_channel_index,
       [:person_id, :retrieval_channel_id],
       "person_id IS NOT NULL AND retrieval_channel_id IS NOT NULL AND topic_id IS NULL"},
      {:incoming_message_routing_rules_one_person_topic_index,
       [:person_id, :channel_config_id, :topic_id],
       "person_id IS NOT NULL AND channel_config_id IS NOT NULL AND retrieval_channel_id IS NULL AND topic_id IS NOT NULL"}
    ]
  end
end
