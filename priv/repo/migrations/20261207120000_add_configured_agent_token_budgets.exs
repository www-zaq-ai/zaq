defmodule Zaq.Repo.Migrations.AddConfiguredAgentTokenBudgets do
  use Ecto.Migration

  def change do
    alter table(:configured_agents) do
      add :generation_max_tokens, :integer, null: false, default: 4_096
      add :reasoning_effort, :string
      add :reasoning_budget_tokens, :integer
    end
  end
end
