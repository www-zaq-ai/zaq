defmodule Zaq.Ingestion.ExternalPermissionsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Zaq.Accounts.{People, PersonChannel}
  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.{Document, ExternalPermissions}
  alias Zaq.Permissions

  setup do
    {:ok, document} = Document.upsert(%{source: "external-permissions/test.md"})
    %{document: document}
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
