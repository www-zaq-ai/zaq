defmodule Zaq.Engine.PeopleGatewayTest do
  use Zaq.DataCase, async: true, group: :people_permission_grants
  use ExUnitProperties
  import Zaq.CommunicationFixtures

  alias Zaq.Accounts.People
  alias Zaq.Accounts.PersonChannel
  alias Zaq.Accounts.PersonSession
  alias Zaq.Engine.PeopleGateway

  test "session commands validate boundaries, return safe metadata, and enforce ownership" do
    {:ok, owner} = People.create_person(%{full_name: "Session gateway owner"})
    {:ok, other} = People.create_person(%{full_name: "Session gateway other"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 60))
    session_id = session.id

    assert {:ok, [listed]} =
             PeopleGateway.dispatch(:list_person_sessions, %{
               person_id: owner.id,
               active_only: true
             })

    assert listed.id == session.id
    refute Map.has_key?(listed, :token_digest)

    assert {:error, :invalid_person_id} =
             PeopleGateway.dispatch(:list_person_sessions, %{person_id: 0, active_only: true})

    assert {:error, :invalid_session} =
             PeopleGateway.dispatch(:revoke_person_session, %{
               person_id: owner.id,
               session_id: "bad"
             })

    assert {:error, :not_found} =
             PeopleGateway.dispatch(:revoke_person_session, %{
               person_id: other.id,
               session_id: session.id
             })

    assert {:ok, %{id: ^session_id}} =
             PeopleGateway.dispatch(:revoke_person_session, %{
               person_id: owner.id,
               session_id: session_id
             })

    assert {:ok, []} =
             PeopleGateway.dispatch(:list_person_sessions, %{
               person_id: owner.id,
               active_only: true
             })
  end

  test "session commands return :not_found for a deleted owner" do
    {:ok, person} = People.create_person(%{full_name: "Deleted session owner"})
    person_id = person.id
    {:ok, _deleted} = People.delete_person(person)
    assert People.get_person(person_id) == nil

    assert {:error, :not_found} =
             PeopleGateway.dispatch(:list_person_sessions, %{
               person_id: person_id,
               active_only: true
             })

    assert {:error, :not_found} =
             PeopleGateway.dispatch(:revoke_person_session, %{
               person_id: person_id,
               session_id: Ecto.UUID.generate()
             })
  end

  test "revoke all rejects invalid person IDs without touching another person's session" do
    {:ok, owner} = People.create_person(%{full_name: "Revoke all owner"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 86_400))

    for person_id <- [0, -1, nil, "0", "bad"] do
      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:revoke_all_person_sessions, %{person_id: person_id})
    end

    assert Zaq.Repo.get(PersonSession, session.id).revoked_at == nil
  end

  test "session commands accept string person IDs and return safe metadata" do
    {:ok, owner} = People.create_person(%{full_name: "String session owner"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 86_400))
    string_id = Integer.to_string(owner.id)

    assert {:ok, [listed]} =
             PeopleGateway.dispatch(:list_person_sessions, %{
               person_id: string_id,
               active_only: true
             })

    assert listed.id == session.id

    assert Map.keys(listed) |> Enum.sort() ==
             [:expires_at, :id, :inserted_at, :last_seen_at, :revoked_at]

    assert {:ok, %{id: session_id}} =
             PeopleGateway.dispatch(:revoke_person_session, %{
               person_id: string_id,
               session_id: session.id
             })

    assert session_id == session.id
    assert Zaq.Repo.get(PersonSession, session.id).revoked_at != nil
  end

  test "session commands reject malformed string person IDs" do
    {:ok, owner} = People.create_person(%{full_name: "Malformed string owner"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 86_400))

    for person_id <- ["", "abc", "0", "-1", "1x", "1.0"] do
      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:list_person_sessions, %{
                 person_id: person_id,
                 active_only: true
               })

      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:revoke_person_session, %{
                 person_id: person_id,
                 session_id: session.id
               })

      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:revoke_all_person_sessions, %{person_id: person_id})
    end
  end

  test "bulk delete rejects malformed legacy IDs without deleting the person" do
    {:ok, existing} = People.create_person(%{full_name: "Bulk delete survivor"})

    assert {:error, :invalid_person_ids} =
             PeopleGateway.dispatch(:bulk_delete, %{person_ids: [existing.id, "#{existing.id}x"]})

    assert People.get_person(existing.id) != nil

    assert {:error, :invalid_person_ids} =
             PeopleGateway.dispatch(:bulk_delete, %{person_ids: [existing.id, "abc"]})

    assert People.get_person(existing.id) != nil
  end

  test "revoke session rejects nonbinary UUIDs without revoking the session" do
    {:ok, owner} = People.create_person(%{full_name: "UUID owner"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 86_400))

    for session_id <- [nil, 42, :invalid, %{}, []] do
      assert {:error, :invalid_session} =
               PeopleGateway.dispatch(:revoke_person_session, %{
                 person_id: owner.id,
                 session_id: session_id
               })
    end

    assert Zaq.Repo.get(PersonSession, session.id).revoked_at == nil
  end

  property "malformed numeric strings are rejected as person IDs" do
    {:ok, owner} = People.create_person(%{full_name: "Property owner"})
    now = DateTime.utc_now(:second)
    session = insert_session(owner, now, DateTime.add(now, 86_400))

    check all(value <- integer(1..1_000_000), max_runs: 30) do
      person_id = "#{value}x"

      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:list_person_sessions, %{
                 person_id: person_id,
                 active_only: true
               })

      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:revoke_person_session, %{
                 person_id: person_id,
                 session_id: session.id
               })

      assert {:error, :invalid_person_id} =
               PeopleGateway.dispatch(:revoke_all_person_sessions, %{person_id: person_id})
    end
  end

  test "permission commands expose explicit matrix and idempotent validated writes" do
    Zaq.Repo.delete_all(Zaq.Accounts.PeoplePermissionGrant)
    {:ok, team} = People.create_team(%{name: "Gateway permissions"})
    params = %{scope: {:team, team.id}, permission: "share_conversations"}
    assert {:ok, first} = PeopleGateway.dispatch(:grant_permission, params)
    assert {:ok, same} = PeopleGateway.dispatch(:grant_permission, params)
    assert same.id == first.id
    assert {:ok, matrix} = PeopleGateway.dispatch(:permissions_matrix, %{})
    assert List.last(matrix.rows).grants == MapSet.new([{:team, team.id}])
    assert hd(matrix.rows).grants == MapSet.new()
    assert {:ok, 1} = PeopleGateway.dispatch(:revoke_permission, params)
    assert {:ok, 0} = PeopleGateway.dispatch(:revoke_permission, params)

    assert {:error, :invalid_scope} =
             PeopleGateway.dispatch(:grant_permission, %{params | scope: nil})

    assert {:error, :invalid_permission} =
             PeopleGateway.dispatch(:revoke_permission, %{params | permission: "execute"})

    assert {:error, :unsupported_people_operation} =
             PeopleGateway.dispatch(:grant_permission, %{})
  end

  test "dispatch(:create) creates a person" do
    attrs = %{"full_name" => "Gateway Person", "email" => "gateway@example.com"}

    assert {:ok, person} = PeopleGateway.dispatch(:create, %{attrs: attrs})
    assert person.full_name == "Gateway Person"
  end

  test "legacy inline rules cannot create or change a channel" do
    for action <- [:add_channel, :update_channel] do
      assert {:error, :invalid_request} = PeopleGateway.dispatch(action, %{rules: []})
    end
  end

  test "dispatch(:bulk_delete) deletes selected people" do
    {:ok, p1} = People.create_person(%{"full_name" => "Delete A", "email" => "del-a@example.com"})
    {:ok, p2} = People.create_person(%{"full_name" => "Delete B", "email" => "del-b@example.com"})

    assert {:ok, %{deleted_count: 2, failed_ids: []}} =
             PeopleGateway.dispatch(:bulk_delete, %{person_ids: [p1.id, p2.id]})
  end

  test "dispatch(:bulk_delete) removes associated channels via cascade" do
    {:ok, person} =
      People.create_person(%{"full_name" => "Chan Person", "email" => "chanp@example.com"})

    {:ok, _channel} =
      People.add_channel(%{
        "person_id" => person.id,
        "platform" => "slack",
        "channel_config_id" => connector_fixture("slack").id,
        "channel_identifier" => "@chanp"
      })

    assert {:ok, %{deleted_count: 1, failed_ids: []}} =
             PeopleGateway.dispatch(:bulk_delete, %{person_ids: [person.id]})

    assert is_nil(Zaq.Repo.get(Zaq.Accounts.Person, person.id))

    assert Zaq.Repo.all(Ecto.Query.from(c in PersonChannel, where: c.person_id == ^person.id)) ==
             []
  end

  test "dispatch/2 returns unsupported error for unknown operation" do
    assert {:error, :unsupported_people_operation} = PeopleGateway.dispatch(:unknown, %{})
  end

  # ── :not_found branches ───────────────────────────────────────────────────

  test "dispatch returns :not_found for person operations when person is missing" do
    missing = -1
    assert {:error, :not_found} = PeopleGateway.dispatch(:get, %{id: missing})
    assert {:error, :not_found} = PeopleGateway.dispatch(:update, %{id: missing, attrs: %{}})
    assert {:error, :not_found} = PeopleGateway.dispatch(:delete, %{id: missing})

    assert {:error, :not_found} =
             PeopleGateway.dispatch(:assign_team, %{person_id: missing, team_id: 1})

    assert {:error, :not_found} =
             PeopleGateway.dispatch(:unassign_team, %{person_id: missing, team_id: 1})
  end

  test "dispatch returns :not_found for team operations when team is missing" do
    missing = -1
    assert {:error, :not_found} = PeopleGateway.dispatch(:get_team, %{id: missing})
    assert {:error, :not_found} = PeopleGateway.dispatch(:update_team, %{id: missing, attrs: %{}})
    assert {:error, :not_found} = PeopleGateway.dispatch(:delete_team, %{id: missing})
  end

  test "dispatch(:update_channel) returns :not_found for missing channel" do
    assert {:error, :not_found} = PeopleGateway.dispatch(:update_channel, %{id: -1, attrs: %{}})
  end

  test "dispatch(:delete_channel) returns :not_found for missing channel" do
    assert {:error, :not_found} = PeopleGateway.dispatch(:delete_channel, %{id: -1})
  end

  # ── update_channel happy path ─────────────────────────────────────────────

  test "dispatch(:update_channel) ignores atom and string ownership attributes" do
    {:ok, owner} = People.create_person(%{full_name: "Owner"})
    {:ok, other} = People.create_person(%{full_name: "Other"})

    {:ok, channel} =
      People.add_channel(%{
        person_id: owner.id,
        platform: "slack",
        channel_config_id: connector_fixture("slack").id,
        channel_identifier: "gateway-owner"
      })

    for attrs <- [
          %{person_id: other.id, username: "Updated"},
          %{"person_id" => other.id, "username" => "Updated"}
        ] do
      assert {:ok, updated} =
               PeopleGateway.dispatch(:update_channel, %{id: channel.id, attrs: attrs})

      assert updated.person_id == owner.id
      assert updated.username == "Updated"
      assert People.get_channel(channel.id).person_id == owner.id
    end
  end

  test "dispatch(:update_channel) updates the channel identifier" do
    ts = System.unique_integer([:positive])

    {:ok, person} =
      People.create_person(%{"full_name" => "Chan Owner #{ts}", "email" => "co#{ts}@example.com"})

    {:ok, channel} =
      People.add_channel(%{
        "person_id" => person.id,
        "platform" => "slack",
        "channel_config_id" => connector_fixture("slack").id,
        "channel_identifier" => "@before-#{ts}"
      })

    assert {:ok, updated} =
             PeopleGateway.dispatch(:update_channel, %{
               id: channel.id,
               attrs: %{channel_identifier: "@after-#{ts}"}
             })

    assert updated.channel_identifier == "@after-#{ts}"
  end

  test "dispatch(:update_resource) updates fields and adds channels" do
    ts = System.unique_integer([:positive])

    {:ok, person} =
      People.create_person(%{
        "full_name" => "Composite #{ts}",
        "email" => "comp#{ts}@example.com"
      })

    assert {:ok, updated} =
             PeopleGateway.dispatch(:update_resource, %{
               id: person.id,
               attrs: %{full_name: "Composite Updated #{ts}"},
               channels: [
                 scoped_channel_attrs(%{platform: "telegram", channel_identifier: "@comp-#{ts}"})
               ]
             })

    assert updated.full_name == "Composite Updated #{ts}"
    assert Enum.any?(updated.channels, &(&1.channel_identifier == "@comp-#{ts}"))
  end

  # ── normalize_id edge cases ───────────────────────────────────────────────

  test "dispatch(:get) accepts a binary string person ID" do
    ts = System.unique_integer([:positive])

    {:ok, person} =
      People.create_person(%{"full_name" => "StringID #{ts}", "email" => "sid#{ts}@example.com"})

    assert {:ok, found} = PeopleGateway.dispatch(:get, %{id: to_string(person.id)})
    assert found.id == person.id
  end

  test "dispatch(:get) handles nil ID via the catch-all normalize_id clause" do
    assert {:error, :not_found} = PeopleGateway.dispatch(:get, %{id: nil})
  end

  defp insert_session(person, inserted_at, expires_at) do
    %PersonSession{}
    |> PersonSession.changeset(%{
      person_id: person.id,
      token_digest: :crypto.strong_rand_bytes(32),
      inserted_at: inserted_at,
      updated_at: inserted_at,
      expires_at: expires_at
    })
    |> Zaq.Repo.insert!()
  end
end
