defmodule Zaq.Repo.Migrations.CreateGatewayEnrollmentState do
  use Ecto.Migration

  def up do
    create table(:gateway_enrollment_state, primary_key: false) do
      add :id, :integer, primary_key: true
      add :phase, :text, null: false
      add :revision, :bigint
      add :sealed_state, :text, null: false
    end

    create constraint(:gateway_enrollment_state, :valid_enrollment_control,
             check: """
             id = 1 AND (
               (phase IN ('legacy', 'active_empty') AND revision IS NULL)
               OR (phase = 'active_present' AND revision IS NOT NULL AND revision > 0)
             )
             """
           )

    flush()

    {:ok, marker} = Zaq.System.EnrollmentState.seal_marker(:legacy, nil, "")

    repo().insert_all(
      "gateway_enrollment_state",
      [%{id: 1, phase: "legacy", sealed_state: marker}],
      log: false,
      telemetry_event: nil
    )

    execute """
    CREATE FUNCTION enforce_legacy_enrollment_setting() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      enrollment_phase text;
    BEGIN
      IF NEW.key = 'system.extension.gateway_state.portal_enrollment_v1' THEN
        SELECT phase INTO enrollment_phase FROM gateway_enrollment_state WHERE id = 1 FOR SHARE;
        IF enrollment_phase IS DISTINCT FROM 'legacy' THEN
          RAISE EXCEPTION 'legacy gateway enrollment setting disabled';
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$;
    """

    execute """
    CREATE TRIGGER protect_legacy_enrollment_setting
    BEFORE INSERT OR UPDATE ON system_configs
    FOR EACH ROW EXECUTE FUNCTION enforce_legacy_enrollment_setting();
    """
  end

  def down do
    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM gateway_enrollment_state WHERE id = 1 AND phase = 'legacy') THEN
        RAISE EXCEPTION 'protected enrollment state cannot be downgraded';
      END IF;
    END;
    $$;
    """

    execute "DROP TRIGGER protect_legacy_enrollment_setting ON system_configs"
    execute "DROP FUNCTION enforce_legacy_enrollment_setting()"
    drop table(:gateway_enrollment_state)
  end
end
