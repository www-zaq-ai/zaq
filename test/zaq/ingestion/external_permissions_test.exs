defmodule Zaq.Ingestion.ExternalPermissionsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Zaq.Accounts.{People, PersonChannel}
  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.{Document, ExternalPermissions}
  alias Zaq.Permissions

  setup do
    {:ok, document} = Document.create(%{source: "external-permissions/test.md"})
    %{document: document}
  end

  test "projects editing rights without granting source management", %{document: document} do
    {:ok, person} = People.create_person(%{full_name: "Source editor"})
    grants = [disk_grant("person", person.id, ["read", "edit", "move", "delete"])]

    assert {:ok, [%{access_rights: ["read", "write"]}]} =
             ExternalPermissions.replace_from_source(document, "disk", "file", grants)
  end

  test "a failed replacement retains the previous projection", %{document: document} do
    {:ok, person} = People.create_person(%{full_name: "Retained reader"})
    {:ok, edit} = People.create_person(%{full_name: "Attempted editor"})
    grants = [disk_grant("person", person.id, ["read"])]

    assert {:ok, [retained]} =
             ExternalPermissions.replace_from_source(document, "disk", "file", grants)

    invalid = [
      disk_grant("person", edit.id, ["edit"]),
      disk_grant("person", 2_147_483_647, ["read"])
    ]

    assert {:error, %Ecto.Changeset{}} =
             ExternalPermissions.replace_from_source(document, "disk", "file", invalid)

    assert [%{id: retained_id, person_id: person_id, access_rights: ["read"]}] =
             Permissions.list_direct(document)

    assert {retained_id, person_id} == {retained.id, person.id}
  end

  test "replaces Disk grants with canonical person and team targets", %{document: document} do
    {:ok, person} = People.create_person(%{full_name: "Disk reader"})
    {:ok, team} = People.create_team(%{name: "Disk editors"})
    {:ok, stale_team} = People.create_team(%{name: "Stale team"})

    assert {:ok, _} =
             Permissions.replace(document, [%{team_id: stale_team.id, access_rights: ["read"]}])

    grants = [
      disk_grant("person", person.id, ["read"]),
      disk_grant("team", team.id, ["read", "write"])
    ]

    assert {:ok, _} = ExternalPermissions.replace_from_source(document, "disk", "file", grants)

    assert Enum.sort(
             Permissions.list_direct(document)
             |> Enum.map(&{&1.person_id, &1.team_id, &1.access_rights})
           ) ==
             Enum.sort([{person.id, nil, ["read"]}, {nil, team.id, ["read", "write"]}])
  end

  property "public grants always target Everyone", %{document: document} do
    check all(
            target_id <-
              StreamData.one_of([StreamData.constant(nil), StreamData.string(:alphanumeric)]),
            max_runs: 20
          ) do
      grant =
        permission(%{"type" => "public", "target_id" => target_id, "access_rights" => ["read"]})

      assert {:ok, _} = ExternalPermissions.replace_from_source(document, "disk", "file", [grant])
      assert [entry] = Permissions.list_direct(document)
      assert entry.team_id == Permissions.everyone_team_id()
      assert is_nil(entry.person_id)
      assert entry.access_rights == ["read"]
      assert Permissions.can?(nil, :read, document)
      refute Permissions.can?(nil, :write, document)
    end
  end

  test "empty rights never grant public or direct team access", %{document: document} do
    {:ok, team} = People.create_team(%{name: "Team with no rights"})

    grants = [
      permission(%{"type" => "public", "access_rights" => []}),
      disk_grant("team", team.id, [])
    ]

    log =
      capture_log(fn ->
        assert {:ok, []} =
                 ExternalPermissions.replace_from_source(document, "disk", "file", grants)
      end)

    assert log =~ ":no_rights"
    assert Permissions.list_direct(document) == []
    refute Permissions.can?(nil, :read, document)
  end

  test "does not grant access or create a channel for an unresolvable provider principal",
       %{document: document} do
    grant = permission(%{"type" => "user", "access_rights" => ["read"]}, "unknown-provider-user")

    log =
      capture_log(fn ->
        assert {:ok, []} =
                 ExternalPermissions.replace_from_source(document, "google_drive", "file", [grant])
      end)

    assert log =~ "Skipped external permission principal"

    refute Repo.exists?(
             from channel in PersonChannel,
               where: channel.channel_identifier == "unknown-provider-user"
           )

    assert Permissions.list_direct(document) == []
  end

  test "removes a stale grant when a blank Disk target cannot be mapped",
       %{document: document} do
    {:ok, team} = People.create_team(%{name: "Previously authorized team"})

    assert {:ok, _} =
             Permissions.replace(document, [%{team_id: team.id, access_rights: ["read"]}])

    assert [%{team_id: team_id, access_rights: ["read"]}] =
             Permissions.list_direct(document)

    assert team_id == team.id

    grant = disk_grant("person", " \t ", ["read"])

    assert {:ok, []} =
             ExternalPermissions.replace_from_source(
               document,
               "disk",
               "missing-identity-file",
               [grant]
             )

    assert Permissions.list_direct(document) == []
    refute Permissions.can?(nil, :read, document)
  end

  property "blank Disk targets do not override a valid team read grant", %{document: document} do
    {:ok, team} = People.create_team(%{name: "Authorized team"})

    check all(
            target_type <- StreamData.member_of(["person", "team"]),
            blank_target <-
              StreamData.string([32, 9, 10], min_length: 1, max_length: 12),
            max_runs: 20
          ) do
      grants = [
        disk_grant("team", team.id, ["read"]),
        disk_grant(target_type, blank_target, ["write"])
      ]

      assert {:ok, _} = ExternalPermissions.replace_from_source(document, "disk", "file", grants)

      assert [entry] = Permissions.list_direct(document)
      assert entry.team_id == team.id
      assert is_nil(entry.person_id)
      assert entry.access_rights == ["read"]
      refute Permissions.can?(nil, :read, document)
    end
  end

  property "unsigned owner metadata cannot create an external person or document grant",
           %{document: document} do
    check all(
            suffix <- StreamData.string(:alphanumeric, min_length: 1, max_length: 12),
            id <- StreamData.one_of([StreamData.constant(nil), StreamData.constant("")]),
            max_runs: 20
          ) do
      candidate_email = "unsigned-#{suffix}@example.test"

      grant =
        permission(
          %{
            "type" => "user",
            "access_rights" => ["read"],
            "principal_key" => "opaque-#{suffix}",
            "owner" => candidate_email,
            "provider_user_id" => candidate_email
          },
          id
        )

      log =
        capture_log(fn ->
          assert {:ok, []} =
                   ExternalPermissions.replace_from_source(
                     document,
                     "google_drive",
                     "unsigned-identity-file",
                     [grant]
                   )
        end)

      assert log =~ ":connector_mismatch"
      assert Permissions.list_direct(document) == []

      refute Repo.exists?(
               from channel in PersonChannel,
                 where: channel.channel_identifier == ^candidate_email
             )
    end
  end

  test "ignores a Disk projection with an unsupported direct target", %{document: document} do
    grant = disk_grant("group", "unknown-group", ["read"])

    log =
      capture_log(fn ->
        assert {:ok, []} =
                 ExternalPermissions.replace_from_source(document, "disk", "file", [grant])
      end)

    assert log =~ ":unsupported_target_type"
    assert Permissions.list_direct(document) == []
  end

  defp disk_grant(type, target, rights) do
    permission(%{"type" => type, "target_id" => to_string(target), "access_rights" => rights})
  end

  defp permission(attributes, id \\ "grant") do
    %Record{id: id, kind: :permission, attributes: attributes}
  end
end
