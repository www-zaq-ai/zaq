defmodule Zaq.Contracts.RecordSourceProvenanceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Plug.Crypto.{KeyGenerator, MessageVerifier}
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Materialization.Handle

  @secret_key_base String.duplicate("source-provenance-test-", 4)
  @opts [secret_key_base: @secret_key_base]

  test "v2 binds source scope, direct parents, revision and the opaque materialization locator" do
    record = record()
    {:ok, sealed} = Provenance.seal(record, %{}, @opts)

    assert {:ok, encoded} = MessageVerifier.verify(sealed.provenance_ref, signing_key())
    assert %{"v" => 2, "claims" => claims} = Jason.decode!(encoded)
    assert claims["provider"] == "google_drive"
    assert claims["config_id"] == 41
    assert {:ok, source} = Provenance.verify_source(sealed, @opts)
    assert source == source_facts(record)
  end

  test "canonical string attributes preserve the issuer's numeric configuration claim" do
    record = record()
    record = %{record | attributes: Map.put(record.attributes, "config_id", "41")}
    {:ok, sealed} = Provenance.seal(record, %{"config_id" => 41}, @opts)

    assert {:ok, %{"config_id" => 41}} = Provenance.verify(sealed, @opts)
    assert {:ok, %{"config_id" => "41"}} = Provenance.verify_source(sealed, @opts)

    for changed <- ["42", "041", "41 "] do
      altered = %{sealed | attributes: Map.put(sealed.attributes, "config_id", changed)}
      assert {:error, :record_provenance_mismatch} = Provenance.verify(altered, @opts)
    end
  end

  test "a stored reference keeps signed source identity without retaining the download handle" do
    assert {:ok, sealed} = Provenance.seal(record(), %{}, @opts)
    assert {:ok, original} = Provenance.verify_ref(sealed.provenance_ref, @opts)

    assert {:ok, stored_ref} =
             Provenance.without_materialization_handle(sealed.provenance_ref, @opts)

    assert {:ok, stored} = Provenance.verify_ref(stored_ref, @opts)
    assert stored == put_in(original, ["source", "materialization_handle"], nil)

    stored_record = %{sealed | provenance_ref: stored_ref, materialization_handle: nil}

    assert {:ok, %{"materialization_handle" => nil}} =
             Provenance.verify_source(stored_record, @opts)

    assert {:error, :record_provenance_mismatch} =
             Provenance.verify(%{sealed | provenance_ref: stored_ref}, @opts)
  end

  test "map permission projections are signed canonically and malformed source fields are refused" do
    permission = %{
      id: "public-grant",
      attributes: %{"principal_type" => "public", "access_rights" => ["read"]}
    }

    record = %{record() | permissions: [permission]}
    assert {:ok, sealed} = Provenance.seal(record, %{}, @opts)
    assert {:ok, claims} = Provenance.verify(sealed, @opts)

    assert [%{"principal" => %{"type" => "public"}, "rights" => ["read"]}] =
             claims["permissions"]["entries"]

    for malformed <- [
          %{record | parent_ids: 42},
          %{record | attributes: Map.put(record.attributes, "config_id", false)}
        ] do
      assert {:ok, incomplete} = Provenance.seal(malformed, %{}, @opts)
      assert {:error, :invalid_source_provenance} = Provenance.verify_source(incomplete, @opts)
    end
  end

  test "changing source facts invalidates provenance, including swaps between valid handles" do
    {:ok, sealed} = Provenance.seal(record(), %{}, @opts)
    other_handle = handle("native-2", 42)
    assert {:ok, _locator} = Handle.verify(other_handle, @opts)

    altered = [
      %{sealed | attributes: Map.put(sealed.attributes, "provider", "sharepoint")},
      %{sealed | attributes: Map.put(sealed.attributes, "config_id", 42)},
      %{sealed | attributes: Map.put(sealed.attributes, "provider_record_id", "native-2")},
      %{sealed | kind: :folder},
      %{sealed | parent_id: "other-parent"},
      %{sealed | parent_ids: ["other-parent"]},
      %{sealed | attributes: Map.put(sealed.attributes, "parent_revision", "revision-2")},
      %{sealed | materialization_handle: other_handle}
    ]

    for record <- altered do
      assert Provenance.verify(record, @opts) == {:error, :record_provenance_mismatch}
      assert Provenance.verify_source(record, @opts) == {:error, :record_provenance_mismatch}
    end
  end

  test "canonical source facts override caller claims and never become copied policy authority" do
    record = record()

    {:ok, sealed} =
      Provenance.seal(
        record,
        %{
          "provider" => "forged-provider",
          "config_id" => 999,
          "source" => %{"parent_ids" => ["forged-parent"], "parent_revision" => "forged"},
          "classification_level" => 999,
          "clearance_level" => 999
        },
        @opts
      )

    assert {:ok, claims} = Provenance.verify(sealed, @opts)
    assert claims["provider"] == "google_drive"
    assert claims["config_id"] == 41
    assert {:ok, source} = Provenance.verify_source(sealed, @opts)
    assert source == source_facts(record)
    refute Map.has_key?(source, "classification_level")
    refute Map.has_key?(source, "clearance_level")

    spoofed = %{
      sealed
      | attributes:
          Map.merge(sealed.attributes, %{"classification_level" => 0, "clearance_level" => 0})
    }

    assert Provenance.verify_source(spoofed, @opts) == {:ok, source}
  end

  test "legacy signatures verify only as legacy evidence, even with copied current source fields" do
    record = record()

    claims =
      record
      |> Provenance.canonical_claims()
      |> Map.delete("source")
      |> Map.put("parent_ids", record.parent_ids)

    for legacy_claims <- [claims, Map.put(claims, "source", source_facts(record))] do
      legacy = %{record | provenance_ref: sign(%{"v" => 1, "claims" => legacy_claims})}

      assert Provenance.verify(legacy, @opts) == {:ok, legacy_claims}
      assert Provenance.verify_source(legacy, @opts) == {:error, :source_refresh_required}
    end
  end

  test "incomplete v2 source identity requires owner refresh rather than a guessed default" do
    record = record()

    for missing <- ["provider", "config_id", "parent_revision"] do
      incomplete = %{record | attributes: Map.delete(record.attributes, missing)}
      {:ok, sealed} = Provenance.seal(incomplete, %{}, @opts)

      assert {:ok, _claims} = Provenance.verify(sealed, @opts)
      assert Provenance.verify_source(sealed, @opts) == {:error, :source_refresh_required}
    end
  end

  test "malformed source scope or parents cannot become usable source facts" do
    record = record()

    malformed = [
      %{record | attributes: Map.put(record.attributes, "config_id", "041")},
      %{record | attributes: Map.put(record.attributes, "config_id", 0)},
      %{record | attributes: Map.put(record.attributes, "provider", %{"invalid" => "provider"})},
      %{record | attributes: Map.put(record.attributes, "parent_revision", [])},
      %{record | parent_ids: ["folder-a", ""]},
      %{record | parent_ids: []},
      %{record | kind: :permission}
    ]

    for invalid <- malformed do
      {:ok, sealed} = Provenance.seal(invalid, %{}, @opts)
      assert Provenance.verify_source(sealed, @opts) == {:error, :invalid_source_provenance}
    end
  end

  test "a root folder can attest an empty direct-parent set without a content handle" do
    root = %{
      record()
      | kind: :folder,
        parent_id: nil,
        parent_ids: [],
        materialization_handle: nil
    }

    {:ok, sealed} = Provenance.seal(root, %{}, @opts)

    assert {:ok, source} = Provenance.verify_source(sealed, @opts)
    assert source == %{source_facts(root) | "kind" => "folder", "parent_ids" => []}
  end

  test "JSON and metadata round trips preserve current source claims" do
    {:ok, sealed} = Provenance.seal(record())
    {:ok, expected} = Provenance.verify_source(sealed)

    for stored <- [Jason.decode!(Jason.encode!(sealed)), Record.metadata(sealed)] do
      assert {:ok, rebuilt} = Record.from_map(stored)
      assert Provenance.verify_source(rebuilt) == {:ok, expected}
    end
  end

  test "provenance contains allowlisted source facts, not raw metadata or credentials" do
    {:ok, sealed} = Provenance.seal(record(), %{}, @opts)
    {:ok, encoded} = MessageVerifier.verify(sealed.provenance_ref, signing_key())
    {:ok, source} = Provenance.verify_source(sealed, @opts)

    assert Enum.sort(Map.keys(source)) ==
             Enum.sort(
               ~w(provider config_id provider_record_id kind parent_ids parent_revision materialization_handle)
             )

    refute encoded =~ "credential-do-not-copy"
    refute encoded =~ "raw-do-not-copy"
    refute encoded =~ @secret_key_base
    refute Map.has_key?(source, "permissions")
  end

  test "strict source verification retains missing, invalid and unknown-version errors" do
    assert Provenance.verify_source(record(), @opts) == {:error, :missing_record_provenance}

    assert Provenance.verify_source(%{record() | provenance_ref: "invalid"}, @opts) ==
             {:error, :invalid_record_provenance}

    assert Provenance.verify_source(%{}, @opts) == {:error, :invalid_record_provenance}

    assert Provenance.verify_source(
             %{record() | provenance_ref: sign(%{"v" => 3, "claims" => %{}})},
             @opts
           ) == {:error, :unsupported_record_provenance}
  end

  property "direct-parent order and duplication do not change the signed source facts" do
    check all(parents <- list_of(string(:alphanumeric, min_length: 1), max_length: 8)) do
      record = %{record() | parent_id: nil, parent_ids: parents}
      {:ok, sealed} = Provenance.seal(record, %{}, @opts)
      {:ok, expected} = Provenance.verify_source(sealed, @opts)
      reordered = %{sealed | parent_ids: Enum.reverse(parents) ++ parents}

      assert Provenance.verify_source(reordered, @opts) == {:ok, expected}
      assert expected["parent_ids"] == Enum.sort(Enum.uniq(parents))
    end
  end

  defp record do
    %Record{
      id: "record-1",
      kind: :file,
      parent_id: "folder-a",
      parent_ids: ["folder-b", "folder-a"],
      materialization_handle: handle("native-1", 41),
      attributes: %{
        "provider" => "google_drive",
        "config_id" => 41,
        "provider_record_id" => "native-1",
        "parent_revision" => "revision-1",
        "api_key" => "credential-do-not-copy"
      },
      raw: %{"provider_internal" => "raw-do-not-copy"}
    }
  end

  defp source_facts(record) do
    %{
      "provider" => "google_drive",
      "config_id" => "41",
      "provider_record_id" => "native-1",
      "kind" => Atom.to_string(record.kind),
      "parent_ids" => Enum.sort(Enum.uniq(record.parent_ids)),
      "parent_revision" => "revision-1",
      "materialization_handle" => record.materialization_handle
    }
  end

  defp handle(file_id, config_id) do
    {:ok, handle} =
      Handle.issue(
        "data_source_document",
        %{"provider" => "google_drive", "file_id" => file_id, "config_id" => config_id},
        @opts
      )

    handle
  end

  defp signing_key, do: KeyGenerator.generate(@secret_key_base, "zaq.record.provenance")
  defp sign(payload), do: MessageVerifier.sign(Jason.encode!(payload), signing_key())
end
