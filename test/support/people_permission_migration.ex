defmodule Zaq.TestSupport.PeoplePermissionMigration do
  @moduledoc false

  alias Zaq.Repo

  @path Path.expand(
          "../../priv/repo/migrations/20261231143100_unify_people_permissions.exs",
          __DIR__
        )
  @version 20_261_231_143_100
  @opts [log: false, migration_lock: false, skip_table_creation: true]

  def migrate(direction) do
    module = Zaq.Repo.Migrations.UnifyPeoplePermissions
    unless Code.ensure_loaded?(module), do: Code.require_file(@path)
    apply(Ecto.Migrator, direction, [Repo, @version, module, @opts])
  end

  def legacy_grant(scope_id, permission) do
    %{rows: [row]} =
      Repo.query!(
        """
        INSERT INTO people_permission_grants (scope_type, scope_id, permission, inserted_at, updated_at)
        VALUES ('team', $1, $2, now(), now())
        RETURNING id, scope_id, permission, inserted_at, updated_at
        """,
        [scope_id, permission]
      )

    row
  end

  def legacy_grants do
    Repo.query!(
      "SELECT id, scope_id, permission, inserted_at, updated_at FROM people_permission_grants ORDER BY id"
    ).rows
  end
end
