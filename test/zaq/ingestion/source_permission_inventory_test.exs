defmodule Zaq.Ingestion.SourcePermissionInventoryTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Accounts.People
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Document, DocumentAccess}
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePermission

  test "ambiguous UUIDs include every indexed copy and grant source without a connector refetch" do
    entry = classified_entry(:ambiguous)
    {:ok, person} = People.create_person(%{full_name: "Indexed reader"})
    {:ok, team} = People.create_team(%{name: "Indexed readers #{Ecto.UUID.generate()}"})
    first = document("data_source/disk/999991/#{entry.entry_id}")
    second = document("data_source/disk/deleted-config/#{entry.entry_id}")
    zero_grants = document("data_source/disk/disabled-config/#{entry.entry_id}")

    {:ok, manual} = Permissions.grant(first, %{person_id: person.id})
    {:ok, copied} = Permissions.grant(first, %{person_id: person.id, source_key: "provider:disk"})

    {:ok, team_grant} =
      Permissions.grant(first, %{team_id: team.id, source_key: "inherited:root"})

    {:ok, public} = Permissions.grant_public(second)

    clean_entry = classified_entry(:unambiguous)
    clean = document("data_source/disk/999991/#{clean_entry.entry_id}")
    {:ok, clean_grant} = Permissions.grant_public(clean)
    unrelated = document("data_source/google_drive/999991/#{entry.entry_id}")
    {:ok, unrelated_grant} = Permissions.grant_public(unrelated)

    assert {:ok, inventory} = inventory([entry, clean_entry])

    assert Enum.map(inventory.documents, & &1.document_id) ==
             Enum.sort([first.id, second.id, zero_grants.id])

    assert Enum.map(inventory.grants, & &1.id) ==
             Enum.sort([manual.id, copied.id, team_grant.id, public.id])

    assert inventory.document_count == 3
    assert inventory.grant_count == 4
    assert clean.id in inventory.preserved_document_ids
    assert Enum.find(inventory.documents, &(&1.document_id == zero_grants.id)).grant_count == 0

    for row <- inventory.documents do
      assert row.entry_ids == [entry.entry_id]
      assert :multiple_roots in row.reasons
      refute Map.has_key?(row, :content)
      refute Map.has_key?(row, :metadata)
    end

    assert second.id in DocumentAccess.list_permitted_document_ids(nil, [], [second.id])

    assert {:error, :report_failed} =
             Repo.transaction(fn ->
               Enum.each(inventory.grants, &Permissions.revoke(nil, &1))
               Repo.rollback(:report_failed)
             end)

    assert Repo.get!(ResourcePermission, copied.id).id == copied.id
    assert second.id in DocumentAccess.list_permitted_document_ids(nil, [], [second.id])

    assert {:ok, :ok} =
             Repo.transaction(fn ->
               Enum.each(inventory.grants, fn grant ->
                 assert :ok = Permissions.revoke(nil, grant)
               end)
             end)

    assert DocumentAccess.list_permitted_document_ids(nil, [], [first.id, second.id]) == []
    assert DocumentAccess.list_permitted_document_ids(person.id, [team.id], [first.id]) == []
    assert Repo.get!(ResourcePermission, clean_grant.id).id == clean_grant.id
    assert Repo.get!(ResourcePermission, unrelated_grant.id).id == unrelated_grant.id
    assert Document.get!(first.id).content == "retained indexed content"
    assert Document.get!(second.id).content == "retained indexed content"
  end

  test "metadata UUID references survive missing configs and duplicate source evidence" do
    entry = classified_entry(:ambiguous)

    doc =
      document("data_source/disk/absent/#{entry.entry_id}", %{
        "provider" => "disk",
        "provider_config_id" => "absent",
        "provider_file_id" => entry.entry_id,
        "materialization_handle" => "opaque-do-not-inspect",
        "private" => "must-not-appear"
      })

    assert {:ok, inventory} = inventory([entry, entry])

    assert [%{document_id: id, entry_ids: [entry_id], references: [reference]}] =
             inventory.documents

    assert id == doc.id
    assert entry_id == entry.entry_id
    assert reference == %{provider: "disk", config_id: "absent", file_id: entry.entry_id}
    refute inspect(inventory) =~ "opaque-do-not-inspect"
    refute inspect(inventory) =~ "must-not-appear"

    metadata_only =
      document("legacy-#{Ecto.UUID.generate()}.md", %{
        "provider" => "disk",
        "provider_config_id" => "deleted",
        "provider_file_id" => entry.entry_id
      })

    assert {:ok, second} = inventory([entry])
    assert Enum.any?(second.documents, &(&1.document_id == metadata_only.id))
  end

  test "qualified historical paths require the supplied source coordinates, never a basename" do
    entry = classified_entry(:ambiguous)
    volume = "volume-#{Ecto.UUID.generate()}"
    scoped_path = "#{volume}/nested/report.md"

    entry = %{
      entry
      | references: [%{config_id: 42, file_id: scoped_path}],
        legacy_sources: [scoped_path]
    }

    legacy = document(scoped_path)
    canonical_path = document("data_source/disk/42/#{scoped_path}")
    same_name = document("different-#{Ecto.UUID.generate()}/nested/report.md")
    bare = document("report.md")
    other_config = document("data_source/disk/43/#{scoped_path}")
    {:ok, unrelated_grant} = Permissions.grant_public(same_name)

    assert {:ok, inventory} = inventory([entry])

    assert Enum.map(inventory.documents, & &1.document_id) ==
             Enum.sort([legacy.id, canonical_path.id])

    refute Enum.any?(
             inventory.documents,
             &(&1.document_id in [same_name.id, bare.id, other_config.id])
           )

    assert Enum.any?(
             inventory.unresolved,
             &(&1.document_id == bare.id and :unqualified_legacy_source in &1.reasons)
           )

    assert Enum.any?(inventory.unresolved, &(&1.document_id == other_config.id))
    assert Repo.get!(ResourcePermission, unrelated_grant.id).id == unrelated_grant.id
  end

  test "conflicting clean references return unresolved evidence rather than choose an owner" do
    first = classified_entry(:unambiguous)
    second = classified_entry(:unambiguous)

    doc =
      document("data_source/disk/1/#{first.entry_id}", %{
        "provider" => "disk",
        "provider_config_id" => "1",
        "provider_file_id" => second.entry_id
      })

    {:ok, grant} = Permissions.grant_public(doc)

    assert {:ok, inventory} = inventory([first, second])
    assert inventory.documents == []
    assert inventory.grants == []

    assert %{entry_ids: entry_ids, reasons: [:conflicting_source_references]} =
             Enum.find(inventory.unresolved, &(&1.document_id == doc.id))

    assert entry_ids == Enum.sort([first.entry_id, second.entry_id])
    assert Repo.get!(ResourcePermission, grant.id).id == grant.id
  end

  test "ambiguous matches cannot be hidden by conflicting or malformed metadata" do
    affected = classified_entry(:ambiguous)
    clean = classified_entry(:unambiguous)

    doc =
      document("data_source/disk/1/#{affected.entry_id}", %{
        "provider" => "disk",
        "provider_config_id" => "1",
        "provider_file_id" => clean.entry_id
      })

    malformed = document("data_source/disk/2/#{affected.entry_id}", %{"provider" => "disk"})

    assert {:ok, inventory} = inventory([affected, clean])
    assert Enum.map(inventory.documents, & &1.document_id) == Enum.sort([doc.id, malformed.id])

    assert :conflicting_source_references in Enum.find(
             inventory.documents,
             &(&1.document_id == doc.id)
           ).reasons

    assert :invalid_source_metadata in Enum.find(
             inventory.documents,
             &(&1.document_id == malformed.id)
           ).reasons

    refute doc.id in inventory.preserved_document_ids
    refute malformed.id in inventory.preserved_document_ids
  end

  test "malformed and unmatched disk references remain visible for common-classifier revalidation" do
    entry = classified_entry(:unambiguous)
    malformed = document("data_source/disk//#{entry.entry_id}")
    unmatched = document("data_source/disk/no-longer-present/#{Ecto.UUID.generate()}")
    assert {:ok, inventory} = inventory([entry])
    assert inventory.documents == []

    assert Enum.any?(
             inventory.unresolved,
             &(&1.document_id == malformed.id and :invalid_source_reference in &1.reasons)
           )

    assert Enum.any?(
             inventory.unresolved,
             &(&1.document_id == unmatched.id and :unmatched_source_reference in &1.reasons)
           )
  end

  test "a clean match cannot hide contradictory provider metadata or incomplete source coordinates" do
    entry = classified_entry(:unambiguous)

    other_provider =
      document("data_source/disk/1/#{entry.entry_id}", %{
        "provider" => "google_drive",
        "provider_config_id" => "1",
        "provider_file_id" => "foreign-file"
      })

    incomplete =
      document("data_source/disk/2/#{entry.entry_id}", %{
        "provider_config_id" => "2",
        "provider_file_id" => entry.entry_id
      })

    unrelated =
      document("data_source/google_drive/3/foreign-file-#{Ecto.UUID.generate()}", %{
        "provider" => "google_drive"
      })

    assert {:ok, inventory} = inventory([entry])
    assert inventory.documents == []
    refute other_provider.id in inventory.preserved_document_ids
    refute incomplete.id in inventory.preserved_document_ids
    assert Enum.any?(inventory.unresolved, &(&1.document_id == other_provider.id))

    assert Enum.any?(
             inventory.unresolved,
             &(&1.document_id == incomplete.id and :invalid_source_metadata in &1.reasons)
           )

    refute Enum.any?(inventory.unresolved, &(&1.document_id == unrelated.id))
  end

  test "invalid snapshot input cannot be interpreted as an empty successful inventory" do
    entry = classified_entry(:ambiguous)

    for invalid <- [
          nil,
          %{},
          [%{entry | status: :unknown}],
          [%{entry | legacy_sources: ["report.md"]}],
          [entry, %{entry | status: :unambiguous}]
        ] do
      assert {:error, :invalid_source_classification} =
               inventory(invalid)
    end
  end

  property "classification order and duplicate references do not change the inventory" do
    entry = classified_entry(:ambiguous)
    clean = classified_entry(:unambiguous)
    doc = document("data_source/disk/1/#{entry.entry_id}")

    check all(order <- shuffle([entry, clean]), duplicates <- integer(0..5), max_runs: 12) do
      assert {:ok, expected} = inventory([entry, clean])

      assert {:ok, actual} =
               inventory(order ++ List.duplicate(entry, duplicates))

      assert actual == expected
      assert Enum.map(actual.documents, & &1.document_id) == [doc.id]
    end
  end

  test "an empty catalog does not silently lose persisted disk references" do
    doc = document("data_source/disk/deleted-config/#{Ecto.UUID.generate()}")
    assert {:ok, inventory} = inventory([])
    assert inventory.documents == []

    assert Enum.any?(
             inventory.unresolved,
             &(&1.document_id == doc.id and :unmatched_source_reference in &1.reasons)
           )
  end

  test "inventory remains complete across document and grant read batches" do
    entry = classified_entry(:ambiguous)
    {:ok, person} = People.create_person(%{full_name: "Batch reader"})

    documents =
      for config_id <- 1..503 do
        doc = document("data_source/disk/#{config_id}/#{entry.entry_id}")
        {:ok, _} = Permissions.grant(doc, %{person_id: person.id, source_key: "provider:disk"})
        doc
      end

    assert {:ok, inventory} = inventory([entry])
    assert inventory.document_count == 503
    assert inventory.grant_count == 503
    assert Enum.map(inventory.documents, & &1.document_id) == Enum.map(documents, & &1.id)
    assert Enum.all?(inventory.documents, &(&1.grant_count == 1))
    assert length(Enum.uniq_by(inventory.grants, & &1.id)) == 503
  end

  test "classification declares its provider scope even when there are no entries" do
    for snapshot <- [
          [],
          %{providers: [], entries: []},
          %{
            providers: ["disk"],
            entries: [classified_entry(:ambiguous) |> Map.put(:provider, "google_drive")]
          }
        ] do
      assert {:error, :invalid_source_classification} =
               Ingestion.inventory_source_permissions(snapshot)
    end
  end

  test "source fingerprint tracks persisted coordinates without depending on content or opaque metadata" do
    entry = classified_entry(:unambiguous)
    doc = document("data_source/disk/42/#{entry.entry_id}")
    assert {:ok, first} = inventory([entry])
    assert first.source_fingerprint =~ ~r/\A[0-9a-f]{64}\z/

    doc =
      doc
      |> Ecto.Changeset.change(
        content: "new content",
        metadata: %{"materialization_handle" => "private opaque value"}
      )
      |> Repo.update!()

    assert {:ok, same} = inventory([entry])
    assert same.source_fingerprint == first.source_fingerprint

    doc
    |> Ecto.Changeset.change(
      metadata: %{
        "provider" => "disk",
        "provider_config_id" => "43",
        "provider_file_id" => entry.entry_id
      }
    )
    |> Repo.update!()

    assert {:ok, changed} = inventory([entry])
    refute changed.source_fingerprint == first.source_fingerprint
    assert changed.preserved_document_ids == first.preserved_document_ids
  end

  defp inventory(entries) do
    Ingestion.inventory_source_permissions(%{providers: ["disk"], entries: entries})
  end

  defp classified_entry(status) do
    %{
      entry_id: Ecto.UUID.generate(),
      provider: "disk",
      status: status,
      reason: if(status == :ambiguous, do: :multiple_roots, else: :unique_root),
      references: [],
      legacy_sources: []
    }
  end

  defp document(source, metadata \\ %{}) do
    {:ok, doc} =
      Document.insert_new(%{
        source: source,
        metadata: metadata,
        content: "retained indexed content"
      })

    doc
  end
end
