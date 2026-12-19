defmodule Zaq.Engine.Notifications.AdminReportTransportTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.NotificationLog

  defmodule EmailConfig do
    def get(:zaq, :channels, _default, _opts), do: %{email: %{bridge: Zaq.Channels.EmailBridge}}
    def get(app, key, default, _opts), do: Application.get_env(app, key, default)
  end

  test "actual SMTP rejection preserves the saved report and is not resent on publication retry" do
    admin_fixture()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_address, port}} = :inet.sockname(listener)
    owner = self()
    server = Task.async(fn -> reject_smtp(listener, owner) end)

    try do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          name: "Report SMTP",
          provider: "email:smtp",
          kind: "retrieval",
          url: "smtp://localhost",
          token: "synthetic-report-token",
          enabled: true,
          settings: %{
            "relay" => "127.0.0.1",
            "port" => Integer.to_string(port),
            "transport_mode" => "plain",
            "from_email" => "system@example.com",
            "from_name" => "Reports"
          }
        })
        |> Repo.insert!()

      assert {:ok, _} = ChannelConfig.set_default_smtp_connector(config.id)

      assert {:ok, report} =
               Notifications.record_admin_report(
                 Ecto.UUID.generate(),
                 %{subject: "Report", body: "Complete entry list"},
                 skip_permissions: true
               )

      opts = [skip_permissions: true, node_router: Zaq.NodeRouter, config: EmailConfig]

      assert {:ok, result} = Notifications.publish_admin_report(report.id, opts)
      assert [%{status: :failed}] = result.results
      [log] = report_logs(report.id)
      assert_received :smtp_rejected, inspect(log.channels_tried)
      assert log.status == "failed"
      assert log.payload["body"] == report.body
      assert length(log.channels_tried) == 1
      assert {:ok, _} = Notifications.publish_admin_report(report.id, opts)
      assert [%{id: id, channels_tried: attempts}] = report_logs(report.id)
      assert id == log.id
      assert attempts == log.channels_tried
    after
      :gen_tcp.close(listener)
      Task.await(server, 5_000)
    end
  end

  defp report_logs(report_id),
    do: Repo.all(from l in NotificationLog, where: l.admin_report_id == ^report_id)

  defp reject_smtp(listener, owner) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :gen_tcp.send(socket, "554 test transport rejection\r\n")
        :gen_tcp.close(socket)
        send(owner, :smtp_rejected)
        reject_smtp(listener, owner)

      {:error, :closed} ->
        :ok
    end
  end
end
