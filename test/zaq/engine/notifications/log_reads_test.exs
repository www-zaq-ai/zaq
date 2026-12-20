defmodule Zaq.Engine.Notifications.LogReadsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Accounts
  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.NotificationLog
  alias Zaq.Event

  test "any current BO user can browse shared logs with preserved filtering and pagination" do
    {user, actor} = bo_reader()
    first = log("Alice", ~U[2026-01-01 00:00:00Z])
    _other = log("Bob", ~U[2026-01-01 00:00:01Z])
    latest = log("ALICE", ~U[2026-01-01 00:00:02Z])
    assert user.role_id != nil

    assert {:ok, %{total: 2, logs: [row]}} =
             Notifications.list_logs(
               %{page: 1, per_page: 1, recipient_filter: "  alice  "},
               actor
             )

    assert row.id == latest.id

    assert {:ok, %{total: 2, logs: [row]}} =
             Notifications.list_logs(%{page: 2, per_page: 1, recipient_filter: "alice"}, actor)

    assert row.id == first.id
    assert {:ok, %{total: 3, logs: all}} = Notifications.list_logs(%{}, actor)
    assert length(all) == 3
    assert {:ok, selected} = Notifications.get_log(to_string(first.id), actor)
    assert selected.payload == first.payload
  end

  test "Engine events use the trusted actor and never request-supplied browsing authority" do
    {_user, actor} = bo_reader()
    log = log("Reader", ~U[2026-01-01 00:00:00Z])
    request = %{actor: actor, user_id: actor.user_id, skip_permissions: true}

    event =
      Event.new(request, :engine, opts: [action: :list_notification_logs, skip_permissions: true])

    assert %{response: {:error, :unauthorized}} = Zaq.NodeRouter.dispatch(event)
    event = %{event | actor: actor}
    assert %{response: {:ok, %{logs: [row], total: 1}}} = Zaq.NodeRouter.dispatch(event)
    assert row.id == log.id

    detail =
      Event.new(%{id: log.id}, :engine, actor: actor, opts: [action: :get_notification_log])

    assert %{response: {:ok, %{id: id}}} = Zaq.NodeRouter.dispatch(detail)
    assert id == log.id
  end

  test "list replies carry table summaries while detail preserves the complete saved body" do
    {_user, actor} = bo_reader()
    body = String.duplicate("Full affected-entry coordinates\n", 1000)

    {:ok, log} =
      NotificationLog.create_log(%{
        sender: "maintenance",
        recipient_name: "Admin",
        payload: %{"subject" => "Complete report", "body" => body}
      })

    assert {:ok, %{logs: [summary], total: 1}} = Notifications.list_logs(%{}, actor)

    assert Enum.sort(Map.keys(summary)) ==
             Enum.sort([:id, :sender, :recipient_name, :channels_tried, :status, :inserted_at])

    refute Map.has_key?(summary, :payload)
    assert {:ok, detail} = Notifications.get_log(log.id, actor)
    assert detail.payload["body"] == body
  end

  test "deleted and password-blocked BO users lose access without a recipient or role bypass" do
    {user, actor} = bo_reader()
    log = log("Reader", ~U[2026-01-01 00:00:00Z])
    user |> change(must_change_password: true) |> Repo.update!()
    assert {:error, :unauthorized} = Notifications.list_logs(%{}, actor)
    assert {:error, :unauthorized} = Notifications.get_log(log.id, actor)
    assert {:ok, _} = Accounts.delete_user(Accounts.get_user!(user.id))
    assert {:error, :unauthorized} = Notifications.list_logs(%{}, actor)
    assert {:error, :unauthorized} = Notifications.get_log(log.id, nil)
  end

  test "malformed, out-of-range and deleted IDs are safe misses" do
    {_user, actor} = bo_reader()
    log = log("Reader", ~U[2026-01-01 00:00:00Z])
    Repo.delete!(log)

    for id <- [
          log.id,
          nil,
          "bad",
          "1x",
          -1,
          0,
          1.2,
          %{},
          9_223_372_036_854_775_808,
          String.duplicate("9", 500)
        ] do
      assert {:error, :not_found} = Notifications.get_log(id, actor)
    end
  end

  test "page, offset, filter size and UTF8 are bounded before log queries" do
    {_user, actor} = bo_reader()

    for params <- [
          nil,
          [],
          %{page: "2"},
          %{page: 0},
          %{page: 1_000_002},
          %{per_page: 0},
          %{per_page: 101},
          %{recipient_filter: String.duplicate("a", 257)},
          %{recipient_filter: <<255>>},
          %{recipient_filter: "e" <> String.duplicate("\u0301", 600)},
          %{recipient_filter: %{}}
        ] do
      assert {:error, :invalid_notification_log_query} = Notifications.list_logs(params, actor)
    end
  end

  property "valid page sizes bound the returned data without changing filtered totals" do
    {_user, actor} = bo_reader()
    for n <- 1..5, do: log("Property reader", DateTime.add(~U[2026-01-01 00:00:00Z], n))

    check all(per_page <- integer(1..100), page <- integer(1..8), max_runs: 20) do
      assert {:ok, %{logs: logs, total: 5}} =
               Notifications.list_logs(
                 %{page: page, per_page: per_page, recipient_filter: "property"},
                 actor
               )

      assert length(logs) <= per_page
      assert length(logs) == min(per_page, max(0, 5 - (page - 1) * per_page))
    end
  end

  defp bo_reader do
    user = staff_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    {user, %{kind: :bo_user, user_id: user.id, subject: to_string(user.id)}}
  end

  defp log(recipient, timestamp) do
    {:ok, row} =
      NotificationLog.create_log(%{
        sender: "system",
        recipient_name: recipient,
        payload: %{"subject" => "Report", "body" => "Full saved content"}
      })

    row |> change(inserted_at: timestamp) |> Repo.update!()
  end
end
