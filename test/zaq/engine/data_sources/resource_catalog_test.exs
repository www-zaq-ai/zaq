defmodule Zaq.Engine.DataSources.ResourceCatalogTest do
  use Zaq.DataCase, async: false

  import Ecto.Query
  import Kernel, except: [node: 1]

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.DataSources.ResourceCatalog
  alias Zaq.Repo

  @trusted [skip_permissions: true]

  defp config(provider \\ "google_drive") do
    %ChannelConfig{}
    |> ChannelConfig.changeset(%{
      name: "Catalog #{System.unique_integer([:positive])}",
      provider: provider,
      kind: "data_source",
      settings:
        if(provider == "disk",
          do: %{"volumes" => [%{"name" => "default", "path" => "."}]},
          else: %{}
        )
    })
    |> Repo.insert!()
  end

  defp node(id, overrides \\ %{}) do
    Map.merge(
      %{
        native_id: id,
        kind: "file",
        parent_ids: ["parent"],
        root: false,
        complete: true,
        revision: "rev"
      },
      overrides
    )
  end

  test "both operations reject implicit trust" do
    cfg = config()

    assert {:error, :unauthorized} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("a")])

    assert {:error, :unauthorized} = ResourceCatalog.lookup_nodes("google_drive", cfg.id, ["a"])

    assert {:error, :unauthorized} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("a")],
               skip_permissions: false
             )
  end

  test "malformed execution, scope and node shapes fail before catalog writes" do
    cfg = config()

    for opts <- [nil, %{}, :trusted] do
      assert {:error, :unauthorized} =
               ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("a")], opts)
    end

    assert {:error, :invalid_scope} =
             ResourceCatalog.upsert_nodes(nil, cfg.id, [node("a")], @trusted)

    for id <- ["garbage", "-1", "+1", "0"] do
      assert {:error, :invalid_scope} =
               ResourceCatalog.upsert_nodes("google_drive", id, [node("a")], @trusted)
    end

    assert {:error, :invalid_node} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [nil], @trusted)

    for invalid <- [
          node("a", %{parent_ids: "parent"}),
          node("a", %{deleted_at: ~N[2026-01-01 00:00:00]})
        ] do
      assert {:error, _} =
               ResourceCatalog.upsert_nodes("google_drive", cfg.id, [invalid], @trusted)
    end

    cfg |> Ecto.Changeset.change(enabled: false) |> Repo.update!()

    assert {:error, :invalid_config} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("a")], @trusted)

    assert Repo.aggregate(ResourceCatalog, :count) == 0
  end

  test "scoped identities preserve arbitrary IDs and return sorted persisted rows" do
    first = config()
    second = config()
    disk = config("disk")
    id = "dossier/日本語/💡"

    for {provider, cfg} <- [{"google_drive", first}, {"google_drive", second}, {"disk", disk}] do
      assert {:ok, [row]} = ResourceCatalog.upsert_nodes(provider, cfg.id, [node(id)], @trusted)
      assert row.native_id == id
      assert row.provider == provider
      assert row.config_id == cfg.id
    end

    assert {:ok, [row]} =
             ResourceCatalog.lookup_nodes(
               "google_drive",
               Integer.to_string(first.id),
               [id],
               @trusted
             )

    assert row.config_id == first.id

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", first.id, ["missing"], @trusted)

    assert {:ok, rows} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               first.id,
               [node("z"), node("a")],
               @trusted
             )

    assert Enum.map(rows, & &1.native_id) == ["a", "z"]
  end

  test "unknown parents remain nil and a proved root has empty parents" do
    cfg = config()

    assert {:ok, [unknown]} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("unknown", %{parent_ids: nil, complete: false})],
               @trusted
             )

    assert unknown.parent_ids == nil

    assert {:ok, [root]} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("root", %{kind: "folder", root: true, parent_ids: []})],
               @trusted
             )

    assert root.parent_ids == []
    assert root.root
  end

  test "reject cast-coercible identity and fact types without writing any rows" do
    cfg = config()

    for bad <- [
          node(123),
          node("bad", %{revision: 123}),
          node("bad", %{parent_ids: [123]}),
          node("bad", %{root: "true"}),
          node("bad", %{complete: "true"})
        ] do
      assert {:error, _} =
               ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("good"), bad], @trusted)
    end

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes(
               "google_drive",
               cfg.id,
               ["good", "123", "bad"],
               @trusted
             )
  end

  test "preserve native ID and revision whitespace byte-for-byte" do
    cfg = config()
    id = "  /日本語  "
    revision = "  opaque revision  "

    assert {:ok, [row]} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node(id, %{revision: revision})],
               @trusted
             )

    assert {row.native_id, row.revision} == {id, revision}
    assert {:ok, [found]} = ResourceCatalog.lookup_nodes("google_drive", cfg.id, [id], @trusted)
    assert {found.native_id, found.revision} == {id, revision}

    assert {:ok, [spaces]} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node(" ", %{revision: " "})],
               @trusted
             )

    assert {spaces.native_id, spaces.revision} == {" ", " "}
  end

  test "reject contradictory facts, unknown keys, and duplicates before any write" do
    cfg = config()

    invalid = [
      node("x", %{root: true}),
      node("x", %{complete: true, parent_ids: nil}),
      node("x", %{parent_ids: []}),
      node("x", %{deleted_at: DateTime.utc_now()}),
      node("x", %{secret: "credential"}),
      node("x", %{kind: "folder", root: true, parent_ids: ["p"]}),
      node("x", %{parent_ids: ["p", "p"]}),
      Map.delete(node("x"), :parent_ids),
      node("x", %{parent_ids: Enum.map(1..257, &Integer.to_string/1)}),
      node(String.duplicate("n", 2049)),
      node("x", %{revision: String.duplicate("r", 1025)})
    ]

    for bad <- invalid do
      assert {:error, _} =
               ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("good"), bad], @trusted)

      assert {:ok, []} =
               ResourceCatalog.lookup_nodes("google_drive", cfg.id, ["good", "x"], @trusted)
    end

    assert {:error, _} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("same"), node("same", %{revision: "other"})],
               @trusted
             )

    assert {:ok, [row]} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("same"), node("same")],
               @trusted
             )

    assert row.native_id == "same"
  end

  test "retry updates only metadata and tombstones remain incomplete" do
    cfg = config()

    assert {:ok, [_]} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("a")], @trusted)

    facts =
      node("a", %{
        revision: "next",
        parent_ids: nil,
        complete: false,
        deleted_at: DateTime.utc_now()
      })

    assert {:ok, [row]} = ResourceCatalog.upsert_nodes("google_drive", cfg.id, [facts], @trusted)
    assert row.revision == "next"
    assert row.parent_ids == nil
    assert row.deleted_at

    assert {:ok, [retry_row]} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [facts], @trusted)

    assert retry_row.config_id == cfg.id
    assert Repo.aggregate(from(r in ResourceCatalog, where: r.native_id == "a"), :count) == 1
  end

  test "limits and malformed input reject whole batch" do
    cfg = config()

    for batch <- [
          [],
          Enum.map(1..1001, &node(Integer.to_string(&1))),
          [node("a"), node(<<0>>)],
          [node("a"), node("b", %{revision: ""})]
        ] do
      assert {:error, _} = ResourceCatalog.upsert_nodes("google_drive", cfg.id, batch, @trusted)
    end

    assert {:error, _} =
             ResourceCatalog.lookup_nodes(
               "google_drive",
               cfg.id,
               Enum.map(1..1001, &Integer.to_string/1),
               @trusted
             )

    assert {:error, _} = ResourceCatalog.lookup_nodes("google_drive", cfg.id, [], @trusted)
    assert Repo.aggregate(ResourceCatalog, :count) == 0
  end

  test "accept exactly 1000 nodes and 256 distinct direct parents" do
    cfg = config()
    parents = Enum.map(1..256, &"parent/#{&1}")
    nodes = [node("node/0000", %{parent_ids: parents}) | Enum.map(1..999, &node("node/#{&1}"))]

    assert {:ok, rows} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, Enum.reverse(nodes), @trusted)

    assert length(rows) == 1000
    assert hd(rows).native_id == "node/0000"
    assert hd(rows).parent_ids == parents
    assert Enum.map(rows, & &1.native_id) == Enum.sort(Enum.map(nodes, & &1.native_id))
  end

  test "late database constraint violation rolls back earlier insert and conflict update" do
    cfg = config()

    assert {:ok, [_]} =
             ResourceCatalog.upsert_nodes("google_drive", cfg.id, [node("existing")], @trusted)

    Repo.query!("""
    ALTER TABLE data_source_resources
      ADD CONSTRAINT catalog_reject_late_node CHECK (native_id <> 'reject')
    """)

    assert {:error, %Ecto.ConstraintError{}} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("new"), node("reject")],
               @trusted
             )

    assert {:ok, []} = ResourceCatalog.lookup_nodes("google_drive", cfg.id, ["new"], @trusted)

    assert {:error, %Ecto.ConstraintError{}} =
             ResourceCatalog.upsert_nodes(
               "google_drive",
               cfg.id,
               [node("existing", %{revision: "updated"}), node("reject")],
               @trusted
             )

    assert {:ok, [row]} =
             ResourceCatalog.lookup_nodes("google_drive", cfg.id, ["existing"], @trusted)

    assert row.revision == "rev"
  end

  test "wrong provider, missing, disabled, archived, or wrong kind configs fail closed on reads and writes" do
    cfg = config()
    disabled = config()
    archived = config()

    wrong_kind =
      Repo.insert!(%ChannelConfig{
        name: "Wrong kind",
        provider: "google_drive",
        kind: "retrieval",
        url: "",
        token: ""
      })

    Repo.update!(Ecto.Changeset.change(disabled, enabled: false))

    Repo.update!(
      Ecto.Changeset.change(archived,
        archived_at: DateTime.utc_now() |> DateTime.truncate(:second),
        enabled: false
      )
    )

    for {provider, id} <- [
          {"disk", cfg.id},
          {"google_drive", -1},
          {"google_drive", disabled.id},
          {"google_drive", archived.id},
          {"google_drive", wrong_kind.id},
          {"bad/name", cfg.id},
          {"google_drive", "0#{cfg.id}"}
        ] do
      assert {:error, _} = ResourceCatalog.upsert_nodes(provider, id, [node("a")], @trusted)
      assert {:error, _} = ResourceCatalog.lookup_nodes(provider, id, ["a"], @trusted)
    end
  end
end
