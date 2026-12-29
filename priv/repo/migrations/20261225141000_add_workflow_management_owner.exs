defmodule Zaq.Repo.Migrations.AddWorkflowManagementOwner do
  use Ecto.Migration

  def change do
    alter table(:workflows) do
      add :managed_by, :string
    end

    execute(
      "SELECT 1",
      """
      DO $$
      BEGIN
        IF EXISTS (SELECT 1 FROM workflows WHERE managed_by IS NOT NULL) THEN
          RAISE EXCEPTION 'Cannot downgrade workflows with managed definitions';
        END IF;
      END
      $$;
      """
    )
  end
end
