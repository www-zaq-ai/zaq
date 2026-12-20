defmodule Zaq.Engine.Notifications.AdminReportPersistenceTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}

  test "a database failure after receipt insertion rolls back publication, and retry preserves the report" do
    admin_fixture()
    second = admin_fixture()

    {:ok, report} =
      Notifications.record_admin_report(
        Ecto.UUID.generate(),
        %{subject: "Report", body: "Complete durable entry list"},
        skip_permissions: true
      )

    trigger = "report_failure_#{report.id}"

    Repo.query!("""
    CREATE FUNCTION pg_temp.#{trigger}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.admin_report_id = #{report.id} AND NEW.recipient_ref_id = #{second.id} THEN
        RAISE EXCEPTION 'simulated receipt persistence failure';
      END IF;
      RETURN NEW;
    END $$
    """)

    Repo.query!("""
    CREATE TRIGGER #{trigger} AFTER INSERT ON notification_logs
    FOR EACH ROW EXECUTE FUNCTION pg_temp.#{trigger}()
    """)

    try do
      assert_raise Postgrex.Error, ~r/simulated receipt persistence failure/, fn ->
        Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)
      end

      assert Repo.aggregate(
               from(l in NotificationLog, where: l.admin_report_id == ^report.id),
               :count
             ) == 0

      persisted = Repo.get!(AdminReport, report.id)
      assert persisted.status == "pending"
      assert persisted.body == "Complete durable entry list"
    after
      Repo.query!("DROP TRIGGER #{trigger} ON notification_logs")
    end

    assert {:ok, _} =
             Notifications.publish_admin_report(report.id, skip_permissions: true, deliver: false)

    assert Repo.aggregate(
             from(l in NotificationLog, where: l.admin_report_id == ^report.id),
             :count
           ) == 2

    assert Repo.get!(AdminReport, report.id).body == "Complete durable entry list"
  end
end
