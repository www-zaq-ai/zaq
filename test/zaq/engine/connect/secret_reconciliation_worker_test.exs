defmodule Zaq.Engine.Connect.SecretReconciliationWorkerTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.Connect.{DeviceAttempt, OAuthAttempt, SecretReconciliationWorker}

  test "reports completed OAuth cleanup when device cleanup rolls back" do
    expires_at = DateTime.add(DateTime.utc_now(), -3600, :second)
    oauth_id = Ecto.UUID.generate()
    device_id = Ecto.UUID.generate()

    Repo.insert!(
      OAuthAttempt.changeset(%OAuthAttempt{}, %{
        id: oauth_id,
        owner_type: "org",
        provider: "example",
        config_fingerprint: <<1>>,
        redirect_uri: "https://example.com/callback",
        expires_at: expires_at
      })
    )

    Repo.insert!(
      DeviceAttempt.changeset(%DeviceAttempt{}, %{
        id: device_id,
        owner_type: "org",
        provider: "example",
        config_fingerprint: <<1>>,
        expires_at: expires_at,
        status: "pending"
      })
    )

    query_handler = make_ref()

    :ok =
      :telemetry.attach(
        query_handler,
        Repo.config()[:telemetry_prefix] ++ [:query],
        &__MODULE__.rollback_device_cleanup/4,
        %{owner: self(), device_id: device_id}
      )

    cleanup_handler = make_ref()

    :ok =
      :telemetry.attach(
        cleanup_handler,
        [:zaq, :connect, :secret_reconciliation],
        &__MODULE__.capture_cleanup/4,
        self()
      )

    on_exit(fn ->
      :telemetry.detach(query_handler)
      :telemetry.detach(cleanup_handler)
    end)

    assert {:error, :reconciliation_failed} =
             SecretReconciliationWorker.perform(%Oban.Job{args: %{}})

    assert_receive {:device_cleanup_rollback, ^device_id, {:error, :test_device_cleanup_rollback}}

    assert_receive {:secret_reconciliation,
                    %{grants_deleted: 0, attempts_deleted: 1} = measurements,
                    %{outcome: :error} = metadata}

    assert is_integer(measurements.duration) and measurements.duration >= 0

    assert Map.keys(measurements) |> Enum.sort() == [
             :attempts_deleted,
             :duration,
             :grants_deleted
           ]

    assert metadata == %{outcome: :error}
    refute Repo.get(OAuthAttempt, oauth_id)
    assert Repo.get(DeviceAttempt, device_id)
  end

  def rollback_device_cleanup(_event, _measurements, metadata, %{owner: owner, device_id: id}) do
    query = metadata[:query] || ""

    if self() == owner and metadata[:source] == "connect_device_attempts" and
         String.starts_with?(query, "DELETE FROM") and metadata[:params] == [id] do
      result = Repo.transaction(fn -> Repo.rollback(:test_device_cleanup_rollback) end)
      send(owner, {:device_cleanup_rollback, id, result})
    end
  end

  def capture_cleanup(_event, measurements, metadata, owner) do
    if self() == owner do
      send(owner, {:secret_reconciliation, measurements, metadata})
    end
  end
end
