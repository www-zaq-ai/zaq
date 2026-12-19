for {module, filename} <- [
      {Zaq.Repo.Migrations.CreateChannelConfigs, "20260308114528_create_channel_configs.exs"},
      {Zaq.Repo.Migrations.AddKindToChannelConfigs,
       "20260310140521_add_kind_to_channel_configs.exs"},
      {Zaq.Repo.Migrations.AddDataSourceResourceCatalog,
       "20261116190000_add_data_source_resource_catalog.exs"}
    ] do
  unless Code.ensure_loaded?(module) do
    Code.require_file(Path.expand("../../../../priv/repo/migrations/#{filename}", __DIR__))
  end
end

defmodule Zaq.Engine.DataSources.ResourceCatalogMigrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.DataSources.ResourceCatalog

  alias Zaq.Repo.Migrations.{
    AddDataSourceResourceCatalog,
    AddKindToChannelConfigs,
    CreateChannelConfigs
  }

  @version 20_261_116_190_000

  setup do
    prefix = "resource_catalog_migration_#{System.unique_integer([:positive])}"
    opts = [prefix: prefix, log: false, migration_lock: false]
    Repo.query!("CREATE SCHEMA #{prefix}")
    :ok = Ecto.Migrator.up(Repo, 20_260_308_114_528, CreateChannelConfigs, opts)
    :ok = Ecto.Migrator.up(Repo, 20_260_310_140_521, AddKindToChannelConfigs, opts)

    Repo.query!(
      "ALTER TABLE #{prefix}.channel_configs ADD COLUMN settings jsonb NOT NULL DEFAULT '{}'::jsonb, ADD COLUMN notification_default boolean NOT NULL DEFAULT false, ADD COLUMN archived_at timestamp without time zone"
    )

    :ok = Ecto.Migrator.up(Repo, @version, AddDataSourceResourceCatalog, opts)

    on_exit(fn -> Repo.query!("DROP SCHEMA IF EXISTS #{prefix} CASCADE") end)

    %{prefix: prefix, opts: opts}
  end

  defp scoped_config(prefix) do
    Repo.insert!(
      %ChannelConfig{
        name: "Scoped",
        provider: "google_drive",
        kind: "data_source",
        url: "",
        token: ""
      },
      prefix: prefix
    )
  end

  defp insert_resource(prefix, config, overrides \\ %{}) do
    fields =
      Map.merge(
        %{
          provider: "google_drive",
          config_id: config.id,
          native_id: "scope/日本語",
          kind: "folder",
          parent_ids: [],
          root: true,
          complete: true,
          revision: "rev"
        },
        overrides
      )

    %ResourceCatalog{}
    |> Ecto.Changeset.change(fields)
    |> Repo.insert!(prefix: prefix)
  end

  test "fresh migration has composite primary key, text columns and basic DB shape constraints",
       %{prefix: prefix} do
    config = scoped_config(prefix)
    long_id = "folder/" <> String.duplicate("é", 300)

    row =
      insert_resource(prefix, config, %{native_id: long_id, revision: String.duplicate("r", 1024)})

    child =
      insert_resource(prefix, config, %{
        native_id: "child",
        kind: "file",
        root: false,
        parent_ids: [long_id]
      })

    assert child.parent_ids == [long_id]

    assert Repo.get_by!(
             ResourceCatalog,
             [provider: "google_drive", config_id: config.id, native_id: long_id],
             prefix: prefix
           ).revision ==
             row.revision

    assert [["provider,config_id,native_id"]] =
             Repo.query!(
               """
               SELECT string_agg(a.attname, ',' ORDER BY k.ord)
               FROM pg_constraint c
               JOIN pg_class t ON t.oid = c.conrelid
               JOIN pg_namespace n ON n.oid = t.relnamespace
               JOIN unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord) ON true
               JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = k.attnum
               WHERE n.nspname = $1 AND t.relname = 'data_source_resources' AND c.contype = 'p'
               """,
               [prefix]
             ).rows

    assert [
             ["native_id", "text", "text"],
             ["parent_ids", "ARRAY", "_text"],
             ["revision", "text", "text"]
           ] =
             Repo.query!(
               """
               SELECT column_name, data_type, udt_name FROM information_schema.columns
               WHERE table_schema = $1 AND table_name = 'data_source_resources'
                 AND column_name IN ('native_id', 'parent_ids', 'revision') ORDER BY column_name
               """,
               [prefix]
             ).rows

    for {name, attrs} <- [
          {"false_root", %{native_id: "false_root", kind: "file", root: true}},
          {"unknown_root",
           %{native_id: "unknown_root", parent_ids: nil, root: true, complete: false}},
          {"empty_leaf", %{native_id: "empty_leaf", parent_ids: [], root: false}},
          {"unknown_complete", %{native_id: "unknown_complete", parent_ids: nil, root: false}},
          {"deleted_complete",
           %{
             native_id: "deleted_complete",
             deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)
           }}
        ] do
      assert_raise Ecto.ConstraintError, ~r/check_constraint/, fn ->
        Repo.transaction(fn -> insert_resource(prefix, config, attrs) end, mode: :savepoint)
      end

      assert Repo.get_by(
               ResourceCatalog,
               [provider: "google_drive", config_id: config.id, native_id: name],
               prefix: prefix
             ) ==
               nil
    end
  end

  test "empty scoped down succeeds even when public contains a row", %{prefix: prefix, opts: opts} do
    public_config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Public",
        provider: "google_drive",
        kind: "data_source",
        settings: %{}
      })
      |> Repo.insert!()

    public_row = insert_resource("public", public_config)
    assert :ok = Ecto.Migrator.down(Repo, @version, AddDataSourceResourceCatalog, opts)

    assert Repo.get_by!(ResourceCatalog,
             provider: "google_drive",
             config_id: public_config.id,
             native_id: public_row.native_id
           ).revision == "rev"

    assert [] ==
             Repo.query!(
               "SELECT table_name FROM information_schema.tables WHERE table_schema = $1 AND table_name = 'data_source_resources'",
               [prefix]
             ).rows
  end

  test "populated scoped down refuses loss even when unrelated public has no matching rows", %{
    prefix: prefix,
    opts: opts
  } do
    config = scoped_config(prefix)
    row = insert_resource(prefix, config)

    assert_raise Postgrex.Error, ~r/cannot remove recorded data-source resource facts/, fn ->
      Ecto.Migrator.down(Repo, @version, AddDataSourceResourceCatalog, opts)
    end

    assert Repo.get_by!(
             ResourceCatalog,
             [provider: "google_drive", config_id: config.id, native_id: row.native_id],
             prefix: prefix
           ).revision == row.revision
  end
end
