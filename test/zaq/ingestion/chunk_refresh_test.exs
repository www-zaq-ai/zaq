defmodule Zaq.Ingestion.ChunkRefreshTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion.{Chunk, ChunkRefresh, Document, DocumentConversion, ExternalPermissions}
  alias Zaq.Permissions
  alias Zaq.Repo

  setup do
    :ok = Chunk.create_table(1536)
  end

  test "early reservations fence older work without changing the searchable document" do
    source = source_record([public_grant()])
    context = context(super_admin())
    indexed = Ecto.UUID.generate()
    older = Ecto.UUID.generate()
    newer = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(indexed, source, "Original", context, nil)
    assert {:ok, _} = Permissions.grant_public(doc)
    assert {:ok, :stored} = ChunkRefresh.insert(indexed, 1, context, &insert(&1, 1, "old"))

    assert {:ok, ^older} = ChunkRefresh.reserve(older, source, context)
    assert {:ok, ^newer} = ChunkRefresh.reserve(newer, source, context)
    assert {:error, :stale_refresh} = ChunkRefresh.reserve(older, source, context)
    assert {:error, :stale_refresh} = ChunkRefresh.start(older, source, "Late", context, older)

    assert {:ok, ^doc} =
             Repo.transaction(fn ->
               assert {:error, :stale_refresh} =
                        ChunkRefresh.insert(indexed, 2, context, &never_insert/1)

               Repo.get!(Document, doc.id)
             end)

    assert [%{content: "old"}] = list_chunks_by_document(doc.id)
    assert Permissions.public?(doc)

    assert {:error, :reservation_required} =
             ChunkRefresh.start(newer, source, "New", context, nil)

    assert {:ok, ^newer} = ChunkRefresh.reserve(newer, source, context)
    assert {:ok, %{id: id}} = ChunkRefresh.start(newer, source, "New", context, newer)
    assert doc.id == id
    assert list_chunks_by_document(id) == []
    assert {:ok, :stored} = ChunkRefresh.insert(newer, 1, context, &insert(&1, 1, "new"))
    assert {:ok, %{id: ^id}} = ChunkRefresh.start(newer, source, "Replay", context, newer)
    assert {:ok, %{id: ^id}} = ChunkRefresh.resume(newer, context, newer)
    assert [%{content: "new"}] = list_chunks_by_document(id)
  end

  test "a supplied reservation must exist and match the source, actor and attempt" do
    source = source_record()
    context = context(super_admin())
    other_context = context(super_admin())
    other_source = source_record([], "fixture_disk")
    id = Ecto.UUID.generate()
    unknown = Ecto.UUID.generate()

    assert {:error, :invalid_refresh_reservation} =
             ChunkRefresh.start(unknown, source, "Unknown", context, unknown)

    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, context)
    refute Document.get_by_source("data_source/fixture_drive/7/file")

    assert {:error, :invalid_refresh_reservation} =
             ChunkRefresh.start(id, source, "Wrong attempt", context, unknown)

    assert {:error, :invalid_refresh_reservation} =
             ChunkRefresh.start(id, source, "Wrong actor", other_context, id)

    assert {:error, :invalid_refresh_reservation} =
             ChunkRefresh.start(id, other_source, "Wrong source", context, id)

    assert {:ok, _doc} = ChunkRefresh.start(id, source, "Valid", context, id)
  end

  test "reserves and starts from verified provenance without signed source metadata" do
    source = source_record()
    context = context(super_admin())
    id = Ecto.UUID.generate()

    assert {:ok, locator} =
             Provenance.seal(%{source | permissions: nil}, %{
               "provider" => "google_drive",
               "config_id" => 7
             })

    assert {:ok, %{"parent_ids" => []} = claims} = Provenance.verify(locator)
    refute Map.has_key?(claims, "source_metadata")

    assert {:ok, ^id} = ChunkRefresh.reserve(id, locator, context)

    assert {:ok,
            %{id: document_id, source: "data_source/fixture_drive/7/file", title: "original.pdf"}} =
             ChunkRefresh.start(id, locator, "Text", context, id)

    assert {:ok, %{id: ^document_id}} = ChunkRefresh.start(id, source, "Text", context, id)
  end

  test "a pending reservation cannot recreate a deleted indexed document" do
    source = source_record()
    context = context(super_admin())
    id = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(Ecto.UUID.generate(), source, "Original", context, nil)
    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, context)
    Zaq.Repo.delete!(doc)

    assert {:error, :stale_refresh} = ChunkRefresh.start(id, source, "Deleted", context, id)
    refute Document.get_by_source(doc.source)
  end

  test "a standalone start supersedes a pending reservation for the same source" do
    source = source_record()
    context = context(super_admin())
    id = Ecto.UUID.generate()

    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, context)

    assert {:ok, doc} =
             ChunkRefresh.start(Ecto.UUID.generate(), source, "Standalone", context, nil)

    assert {:error, :stale_refresh} = ChunkRefresh.start(id, source, "Delayed", context, id)
    assert %{content: "Standalone"} = Document.get_by_source(doc.source)
  end

  test "imports all effective rights for a principal with overlapping Disk grants" do
    {:ok, person} =
      People.create_person(%{full_name: "Disk editor", email: "disk-editor@example.org"})

    permissions =
      Enum.map([{"direct", false, "read"}, {"parent", true, "write"}], fn {id, inherited?, right} ->
        %Record{
          id: id,
          kind: :permission,
          attributes: %{
            "type" => "person",
            "target_id" => to_string(person.id),
            "access_rights" => [right],
            "inherited" => inherited?
          }
        }
      end)

    assert {:ok, doc} =
             ChunkRefresh.start(
               Ecto.UUID.generate(),
               source_record(permissions, "fixture_disk"),
               "Text",
               context(super_admin()),
               nil
             )

    assert {:ok, _} = ExternalPermissions.replace_from_source(doc, "disk", "file", permissions)
    assert [%{person_id: id, access_rights: ["read", "write"]}] = Permissions.list(doc)
    assert id == person.id
  end

  test "replaying setup and an acknowledged-or-not insert retains successes until a newer refresh" do
    user = super_admin()
    source = source_record()
    context = context(user)
    first = Ecto.UUID.generate()
    second = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(first, source, "First", context, nil)
    assert {:ok, :stored} = ChunkRefresh.insert(first, 1, context, &insert(&1, 1, "first"))
    assert {:ok, :stored} = ChunkRefresh.insert(first, 2, context, &insert(&1, 2, "second"))
    assert {:ok, :already_stored} = ChunkRefresh.insert(first, 1, context, &never_insert/1)

    assert {:ok, %{id: id, chunk_refresh_id: ^first}} =
             ChunkRefresh.start(first, source, "Retry", context, nil)

    assert id == doc.id
    assert Document.get(id).content == "First"
    assert Enum.map(list_chunks_by_document(id), & &1.content) == ["first", "second"]

    assert {:ok, %{id: ^id}} = ChunkRefresh.start(second, source, "Replacement", context, nil)
    assert {:ok, :stored} = ChunkRefresh.insert(second, 1, context, &insert(&1, 1, "new"))
    assert {:error, :stale_refresh} = ChunkRefresh.start(first, source, "Old", context, nil)
    assert {:error, :stale_refresh} = ChunkRefresh.insert(first, 2, context, &never_insert/1)
    assert [%{content: "new"}] = list_chunks_by_document(id)
  end

  test "failed inserts do not discard previous chunks and can be retried" do
    user = super_admin()
    source = source_record()
    context = context(user)
    id = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(id, source, "Markdown", context, nil)
    assert {:ok, :stored} = ChunkRefresh.insert(id, 1, context, &insert(&1, 1, "kept"))

    assert {:error, :invalid_vector} =
             ChunkRefresh.insert(id, 2, context, fn _ -> {:error, :invalid_vector} end)

    assert [%{content: "kept"}] = list_chunks_by_document(doc.id)
    assert {:ok, :stored} = ChunkRefresh.insert(id, 2, context, &insert(&1, 2, "retried"))
  end

  test "denies missing and non-admin actors, invalid tokens, and handle-only input" do
    source = source_record()
    id = Ecto.UUID.generate()
    admin = super_admin()
    plain_user = AccountsFixtures.user_fixture()

    assert {:error, :unauthorized} = ChunkRefresh.start(id, source, "text", %{}, nil)

    assert {:error, :unauthorized} =
             ChunkRefresh.start(id, source, "text", context(plain_user), nil)

    forged = %{source | provenance_ref: source.provenance_ref <> "tampered"}

    assert {:error, :invalid_source_record} =
             ChunkRefresh.start(id, forged, "text", context(admin), nil)

    handle_only = %{source | provenance_ref: nil, materialization_handle: "read-only"}

    assert {:error, :invalid_source_record} =
             ChunkRefresh.start(id, handle_only, "text", context(admin), nil)

    refute Repo.exists?(Document)
  end

  test "missing snapshot permissions do not prevent replacing content or change grants" do
    user = super_admin()
    source = source_record(nil)
    {:ok, doc} = Document.create(%{source: "data_source/fixture_drive/7/file", content: "Old"})
    assert {:ok, _} = Permissions.grant_public(doc)
    assert {:ok, _chunk} = insert(doc, 1, "Old")

    assert {:ok, refreshed} =
             ChunkRefresh.start(Ecto.UUID.generate(), source, "Replacement", context(user), nil)

    assert refreshed.id == doc.id
    assert Document.get(doc.id).content == "Replacement"
    assert list_chunks_by_document(doc.id) == []
    assert Permissions.public?(doc)
  end

  test "only permission sync removes grants on an explicitly empty provider projection" do
    user = super_admin()
    fresh_projection = source_record([])
    {:ok, document} = Document.create(%{source: "data_source/fixture_drive/7/file"})
    assert {:ok, _} = Permissions.grant_public(document)

    assert {:ok, refreshed} =
             ChunkRefresh.start(
               Ecto.UUID.generate(),
               fresh_projection,
               "text",
               context(user),
               nil
             )

    assert refreshed.id == document.id
    assert Permissions.public?(refreshed)

    assert {:ok, []} =
             ExternalPermissions.replace_from_source(refreshed, "google_drive", "file", [])

    refute Permissions.public?(refreshed)
  end

  test "sync imports Disk grants without treating raw fields as ACLs" do
    user = super_admin()

    {:ok, person} =
      People.create_person(%{full_name: "Disk reader", email: "disk-reader@example.org"})

    permission = %Record{
      id: "disk-person",
      kind: :permission,
      attributes: %{
        "type" => "person",
        "target_id" => to_string(person.id),
        "access_rights" => ["read"]
      }
    }

    source = source_record([permission], "fixture_disk")

    modified = %{
      source
      | permissions: [%{permission | raw: %{"type" => "public", "access_rights" => ["write"]}}],
        owners: [%{"type" => "public"}]
    }

    assert {:ok, document} =
             ChunkRefresh.start(Ecto.UUID.generate(), modified, "text", context(user), nil)

    assert Permissions.list(document) == []

    assert {:ok, _} =
             ExternalPermissions.replace_from_source(
               document,
               "disk",
               "file",
               modified.permissions
             )

    assert [%{person_id: person_id, access_rights: ["read"]}] = Permissions.list(document)
    assert person_id == person.id
    refute Permissions.public?(document)
  end

  test "sync preserves a provider reader after the permission Record crosses a JSON boundary" do
    user = super_admin()
    email = "provider-reader@example.org"

    permission = %Record{
      id: "provider-user",
      kind: :permission,
      attributes: %{
        "principal_type" => "user",
        "principal_key" => email,
        "role" => "reader",
        "access_rights" => ["read"]
      },
      raw: %{"emailAddress" => email}
    }

    source = source_record([permission])
    {:ok, restored} = source |> Jason.encode!() |> Jason.decode!() |> Record.from_map()

    assert {:ok, doc} =
             ChunkRefresh.start(Ecto.UUID.generate(), restored, "text", context(user), nil)

    assert Permissions.list(doc) == []

    assert {:ok, _} =
             ExternalPermissions.replace_from_source(
               doc,
               "google_drive",
               "file",
               restored.permissions
             )

    assert [%{person_id: person_id, access_rights: ["read"]}] = Permissions.list(doc)
    assert People.get_person(person_id).email == email
  end

  test "a display projection cannot add grants absent from the signed snapshot" do
    user = super_admin()
    source = source_record([])
    forged = %{source | permissions: [public_grant()]}

    assert {:error, :record_provenance_mismatch} = Provenance.verify(forged)

    assert {:ok, doc} =
             ChunkRefresh.start(Ecto.UUID.generate(), forged, "text", context(user), nil)

    refute Permissions.public?(doc)
  end

  test "chunk replay reads identity under lock without selecting document content or the vector" do
    context = context(super_admin())
    id = Ecto.UUID.generate()
    source = source_record()

    assert {:ok, _} =
             ChunkRefresh.start(id, source, String.duplicate("a", 5_000_000), context, nil)

    assert {:ok, :stored} = ChunkRefresh.insert(id, 1, context, &insert(&1, 1, "text"))

    handler = make_ref()
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:zaq, :repo, :query],
        fn _, _, metadata, _ ->
          if self() == owner and metadata.source in ["documents", "chunks"] do
            send(owner, {:query, metadata.source, metadata.query})
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{chunk_refresh_id: ^id}} = ChunkRefresh.start(id, source, "Retry", context, nil)
    assert_received {:query, "documents", start_query}
    assert start_query =~ "FOR UPDATE"
    refute start_query =~ ~s("content")
    refute start_query =~ ~s("metadata")
    refute_received {:query, "documents", _}

    assert {:ok, %{chunk_refresh_id: ^id}} = ChunkRefresh.resume(id, context, nil)
    assert_received {:query, "documents", resume_query}
    assert resume_query =~ "FOR UPDATE"
    refute resume_query =~ ~s("content")
    refute resume_query =~ ~s("metadata")

    assert {:ok, :already_stored} = ChunkRefresh.insert(id, 1, context, &never_insert/1)
    assert_received {:query, "documents", lock_query}
    assert lock_query =~ "FOR UPDATE"
    refute lock_query =~ ~s("content")
    refute lock_query =~ ~s("metadata")
    assert_received {:query, "chunks", replay_query}
    refute replay_query =~ ~s("embedding")
  end

  test "an attempt cannot be resumed with a different embedding configuration" do
    user = super_admin()
    source = source_record()
    id = Ecto.UUID.generate()
    ctx = Map.put(context(user), :embedding_configuration, %{model: "first", dimension: 16})

    assert {:ok, _doc} = ChunkRefresh.start(id, source, "text", ctx, nil)
    changed = %{ctx | embedding_configuration: %{model: "second", dimension: 16}}
    assert {:error, :embedding_configuration_changed} = ChunkRefresh.resume(id, changed, nil)
  end

  test "an older signed projection cannot restore a revoked indexed grant" do
    context = context(super_admin())
    snapshot = source_record([public_grant()])

    assert {:ok, doc} =
             ChunkRefresh.start(Ecto.UUID.generate(), snapshot, "original", context, nil)

    refute Permissions.public?(doc)

    assert {:ok, _} =
             Permissions.replace(doc, [
               %{team_id: Permissions.everyone_team_id(), access_rights: ["read"]}
             ])

    assert Permissions.public?(doc)
    assert {:ok, []} = Permissions.replace(doc, [])

    assert {:ok, %{id: id}} =
             ChunkRefresh.start(Ecto.UUID.generate(), snapshot, "replacement", context, nil)

    assert id == doc.id
    refute Permissions.public?(doc)
  end

  test "resumes an initialized reservation after replaying its reservation" do
    source = source_record()
    ctx = Map.put(context(super_admin()), :defer_index_cache_invalidation, true)
    id = Ecto.UUID.generate()

    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, ctx)
    assert {:ok, doc} = ChunkRefresh.start(id, source, "Original", ctx, id)
    assert {:ok, :stored} = ChunkRefresh.insert(id, 1, ctx, &insert(&1, 1, "kept"))
    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, ctx)
    assert {:ok, %{id: document_id, chunk_refresh_id: ^id}} = ChunkRefresh.resume(id, ctx, id)

    assert document_id == doc.id
    assert Document.get(doc.id).content == "Original"
    assert [%{chunk_index: 1, content: "kept"}] = list_chunks_by_document(doc.id)
  end

  test "rolls back a partial chunk write after a connection error and permits retry" do
    source = source_record()
    ctx = Map.put(context(super_admin()), :defer_index_cache_invalidation, true)
    id = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(id, source, "Original", ctx, nil)
    assert {:ok, :stored} = ChunkRefresh.insert(id, 1, ctx, &insert(&1, 1, "kept"))

    assert {:error, :chunk_insert_failed} =
             ChunkRefresh.insert(id, 2, ctx, fn document ->
               assert {:ok, _chunk} = insert(document, 2, "uncommitted")
               raise DBConnection.ConnectionError, message: "forced chunk connection error"
             end)

    assert Chunk.index_exists?(doc.id, 1)
    refute Chunk.index_exists?(doc.id, 2)

    assert {:ok, :stored} = ChunkRefresh.insert(id, 2, ctx, &insert(&1, 2, "retried"))

    assert Enum.map(list_chunks_by_document(doc.id), &{&1.chunk_index, &1.content}) ==
             [{1, "kept"}, {2, "retried"}]
  end

  test "a pending reservation cannot be resumed or written before start" do
    source = source_record()
    ctx = Map.put(context(super_admin()), :defer_index_cache_invalidation, true)
    id = Ecto.UUID.generate()

    assert {:ok, ^id} = ChunkRefresh.reserve(id, source, ctx)
    assert {:error, :refresh_not_found} = ChunkRefresh.resume(id, ctx, id)
    assert {:error, :refresh_not_found} = ChunkRefresh.insert(id, 1, ctx, &never_insert/1)
    refute Document.get_by_source("data_source/fixture_drive/7/file")
  end

  test "deleting a document makes its initialized refresh stale" do
    source = source_record()
    ctx = Map.put(context(super_admin()), :defer_index_cache_invalidation, true)
    id = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(id, source, "Original", ctx, nil)
    assert {:ok, _deleted} = Document.delete(doc)
    refute Document.get(doc.id)
    assert %ChunkRefresh{initialized: true, document_id: nil} = Repo.get!(ChunkRefresh, id)
    assert {:error, :stale_refresh} = ChunkRefresh.resume(id, ctx, nil)
    refute Document.get_by_source(doc.source)
  end

  test "rejects refresh IDs that are not UUID text" do
    ctx = context(super_admin())

    for input <- ["not-a-uuid", <<0::128>>, nil] do
      assert {:error, :invalid_refresh_id} = ChunkRefresh.resume(input, ctx, nil)
    end
  end

  test "invalid Markdown cannot overwrite an accepted document" do
    source = source_record()
    ctx = Map.put(context(super_admin()), :defer_index_cache_invalidation, true)
    id = Ecto.UUID.generate()

    assert {:ok, doc} = ChunkRefresh.start(id, source, "Original", ctx, nil)
    assert {:ok, :stored} = ChunkRefresh.insert(id, 1, ctx, &insert(&1, 1, "kept"))
    oversized = String.duplicate("a", DocumentConversion.markdown_limit(ctx) + 1)

    for bad_markdown <- [nil, oversized] do
      new_id = Ecto.UUID.generate()

      assert {:error, :invalid_markdown} =
               ChunkRefresh.start(new_id, source, bad_markdown, ctx, nil)

      refute Repo.get(ChunkRefresh, new_id)
      assert Document.get(doc.id).content == "Original"
      assert Document.get(doc.id).chunk_refresh_id == id
      assert [%{chunk_index: 1, content: "kept"}] = list_chunks_by_document(doc.id)
    end
  end

  property "rejects arbitrary raw 16-byte values as refresh ID text" do
    ctx = context(super_admin())

    check all(raw_id <- StreamData.binary(length: 16), max_runs: 20) do
      assert ChunkRefresh.resume(raw_id, ctx, nil) == {:error, :invalid_refresh_id}
    end
  end

  defp context(user), do: %{actor: %{user_id: user.id}}

  defp super_admin, do: AccountsFixtures.super_admin_fixture(%{must_change_password: false})

  defp source_record(permissions \\ [], provider \\ "fixture_drive") do
    record = %Record{
      id: "file",
      kind: :file,
      name: "original.pdf",
      permissions: permissions,
      attributes: %{"provider" => provider, "config_id" => "7", "provider_record_id" => "file"}
    }

    {:ok, record} =
      Provenance.seal(record, %{
        "provider" => provider,
        "config_id" => 7,
        "source_metadata" => %{"name" => record.name}
      })

    record
  end

  defp public_grant do
    %Record{
      id: "public",
      kind: :permission,
      attributes: %{"type" => "public", "access_rights" => ["read"]}
    }
  end

  defp insert(document, index, content) do
    Chunk.create(%{document_id: document.id, chunk_index: index, content: content})
  end

  defp never_insert(_document), do: flunk("a replay must not insert another chunk")
end
