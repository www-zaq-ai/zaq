unless Code.ensure_loaded?(Zaq.Repo.Migrations.AddVerifiedDocumentSourceBinding) do
  Code.require_file(
    Path.expand(
      "../../../priv/repo/migrations/20261117020000_add_verified_document_source_binding.exs",
      __DIR__
    )
  )
end

defmodule Zaq.Ingestion.SourceBindingMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Repo.Migrations.AddVerifiedDocumentSourceBinding
  alias Zaq.ResourcePolicies.ResourceRef

  @version 20_261_117_020_000

  setup do
    prefix = "binding_migration_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE SCHEMA #{prefix}")

    Repo.query!(
      "CREATE TABLE #{prefix}.documents (id bigserial PRIMARY KEY, source text NOT NULL)"
    )

    Repo.query!("INSERT INTO #{prefix}.documents (source) VALUES ('legacy')")
    opts = [prefix: prefix, log: false, migration_lock: false]
    on_exit(fn -> Repo.query!("DROP SCHEMA IF EXISTS #{prefix} CASCADE") end)
    %{prefix: prefix, opts: opts}
  end

  test "old rows stay unbound and partial binding is refused", %{prefix: prefix, opts: opts} do
    assert :ok = Ecto.Migrator.up(Repo, @version, AddVerifiedDocumentSourceBinding, opts)

    assert %{rows: [[nil, nil]]} =
             Repo.query!(
               "SELECT source_policy_type, source_native_id FROM #{prefix}.documents WHERE source = 'legacy'"
             )

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "INSERT INTO #{prefix}.documents (source, source_policy_type) VALUES ('partial', 'storage_entry')"
      )
    end
  end

  test "bound rows block down in own prefix; empty binding allows it", %{
    prefix: prefix,
    opts: opts
  } do
    assert :ok = Ecto.Migrator.up(Repo, @version, AddVerifiedDocumentSourceBinding, opts)

    Repo.query!(
      "INSERT INTO #{prefix}.documents (source, source_policy_type, source_policy_id, source_kind, source_provider, source_config_id, source_native_id) VALUES ('bound', 'storage_entry', '#{Ecto.UUID.generate()}', 'file', 'disk', '1', '#{Ecto.UUID.generate()}')"
    )

    assert_raise Postgrex.Error, fn ->
      Ecto.Migrator.down(Repo, @version, AddVerifiedDocumentSourceBinding, opts)
    end

    Repo.query!("DELETE FROM #{prefix}.documents WHERE source = 'bound'")
    assert :ok = Ecto.Migrator.down(Repo, @version, AddVerifiedDocumentSourceBinding, opts)
    assert %{rows: [["legacy"]]} = Repo.query!("SELECT source FROM #{prefix}.documents")
  end

  test "a complete route without file kind fails the database shape constraint", %{
    prefix: prefix,
    opts: opts
  } do
    assert :ok = Ecto.Migrator.up(Repo, @version, AddVerifiedDocumentSourceBinding, opts)

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "INSERT INTO #{prefix}.documents (source, source_policy_type, source_policy_id, source_provider, source_config_id, source_native_id) VALUES ('no-kind', 'storage_entry', $1, 'disk', '1', $1)",
        [Ecto.UUID.generate()]
      )
    end
  end

  test "native UTF-8 ID with SOH, slash and Unicode survives scoped text columns", %{
    prefix: prefix,
    opts: opts
  } do
    assert :ok = Ecto.Migrator.up(Repo, @version, AddVerifiedDocumentSourceBinding, opts)
    native_id = "folder/\x01漢字"

    assert {:ok, {"data_source", encoded}} =
             ResourceRef.data_source("google_drive", "12", native_id)

    Repo.query!(
      "INSERT INTO #{prefix}.documents (source, source_policy_type, source_policy_id, source_kind, source_provider, source_config_id, source_native_id) VALUES ('control-byte', 'data_source', $1, 'file', 'google_drive', '12', $2)",
      [encoded, native_id]
    )

    assert %{rows: [[^encoded, ^native_id]]} =
             Repo.query!(
               "SELECT source_policy_id, source_native_id FROM #{prefix}.documents WHERE source = 'control-byte'"
             )

    assert_raise Postgrex.Error, fn ->
      Ecto.Migrator.down(Repo, @version, AddVerifiedDocumentSourceBinding, opts)
    end
  end
end
