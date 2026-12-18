defmodule Zaq.Engine.HistoryDeliveryWorkerTest do
  use Zaq.DataCase, async: true
  use Oban.Testing, repo: Zaq.Repo

  alias Zaq.Engine.{HistoryDeliveryWorker, HistoryIngress}
  alias Zaq.Repo

  test "invalid references cannot create a recovery job" do
    delivery = %{
      confirmation: :confirmed,
      kind: :channel,
      provider: "mattermost",
      channel_config_id: 999_999,
      channel_id: "room",
      user_message_id: Ecto.UUID.generate(),
      assistant_message_id: Ecto.UUID.generate(),
      message_id: "provider-message",
      content: "answer"
    }

    assert {:error, :invalid_delivery_scope} = HistoryIngress.capture_confirmed(delivery)
    refute_enqueued(worker: HistoryDeliveryWorker)
    assert {:error, :invalid_delivery_scope} = HistoryIngress.capture_confirmed(delivery)
    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "pending generation and failed delivery never schedule a history retry" do
    for confirmation <- [:pending, :failed, nil] do
      assert {:error, :unconfirmed_delivery} =
               HistoryIngress.capture_confirmed(%{confirmation: confirmation})
    end

    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "missing durable confirmation is terminal and malformed jobs are cancelled" do
    missing_id = Ecto.UUID.generate()

    assert {:cancel, :missing_confirmation} =
             perform_job(HistoryDeliveryWorker, %{"message_id" => missing_id})

    refute_enqueued(worker: HistoryDeliveryWorker)

    for {job, result} <- [
          {%Oban.Job{args: %{}}, {:cancel, :unconfirmed_delivery}},
          {%Oban.Job{args: %{"message_id" => missing_id, "extra" => "legacy"}},
           {:cancel, :unconfirmed_delivery}},
          {%Oban.Job{args: %{"message_id" => nil}}, {:cancel, :missing_confirmation}}
        ] do
      assert ^result = HistoryDeliveryWorker.perform(job)
    end

    refute_enqueued(worker: HistoryDeliveryWorker)
  end

  test "reference-only jobs remain retryable when confirmation storage is unavailable" do
    id = Ecto.UUID.generate()
    job = %Oban.Job{args: %{"message_id" => id}}
    unavailable_repo = :history_delivery_worker_unavailable_repo

    assert Process.whereis(unavailable_repo) == nil
    previous_repo = Repo.put_dynamic_repo(unavailable_repo)

    try do
      assert_raise RuntimeError, ~r/could not lookup Ecto repo/, fn ->
        HistoryIngress.associate_confirmation(id)
      end

      assert {:error, :history_association_unavailable} =
               HistoryDeliveryWorker.perform(job)
    after
      Repo.put_dynamic_repo(previous_repo)
    end

    refute_enqueued(worker: HistoryDeliveryWorker)
  end
end
