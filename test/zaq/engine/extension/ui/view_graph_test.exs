defmodule Zaq.Engine.Extension.UI.ViewGraphTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiNode, UiRegion, UiVersionedKey, UiView}
  alias Zaq.Engine.Extension.UI.{Registry, ViewGraph}
  alias Zaq.ExtensionGateway.UIVectors

  setup_all do
    names = ~w(discover manifest history_twenty_rows history_empty_body unknown_region
      duplicate_region duplicate_child_reference old_table_missing_regions
      too_many_nodes too_many_regions_in_node too_many_regions_in_view local_accordion)

    %{vectors: UIVectors.load(names)}
  end

  test "uses the exact selected profiles on the peer's complete history and optional accordion",
       %{vectors: vectors} do
    %{payload: {:ui_request, %{operation: {:discover, discover}}}} = vectors["discover"]
    %{payload: {:ui_reply, %{outcome: {:manifest, manifest}}}} = vectors["manifest"]

    assert {:ok, registry} =
             Registry.select(discover.renderer_offers, manifest.selected_renderers)

    for name <- ~w(history_twenty_rows history_empty_body local_accordion) do
      view = fixture_view(vectors, name)
      assert {:ok, graph} = ViewGraph.build(view, registry), name
      assert graph.root_id == view.root_node_id
      assert map_size(graph.nodes) == length(view.nodes)
    end
  end

  test "selects at most one supported version per offered key" do
    text = profile("zaq.field.text")
    protected = %{text | version: 2}

    assert {:ok, registry} = Registry.select([text, protected], [protected])
    assert {:ok, %{version: 2}} = Registry.fetch(registry, text.key)
    assert {:error, :invalid_renderer_selection} = Registry.select([text], [protected])

    assert {:error, :invalid_renderer_selection} =
             Registry.select([text, protected], [text, protected])

    assert {:error, :invalid_renderer_offer} = Registry.select([text, text], [text])
    assert {:error, :invalid_renderer_offer} = Registry.select([%{text | version: 3}], [])
    assert {:error, :invalid_renderer_offer} = Registry.select(List.duplicate(text, 65), [])
  end

  test "rejects malformed peer regions and view budgets", %{vectors: vectors} do
    registry = registry(~w(zaq.group.stack zaq.group.section zaq.display.text zaq.table.native))

    for {name, reason} <- [
          {"unknown_region", :invalid_region},
          {"duplicate_region", :invalid_region},
          {"duplicate_child_reference", :invalid_graph},
          {"old_table_missing_regions", :invalid_region},
          {"too_many_nodes", :view_too_large},
          {"too_many_regions_in_node", :view_too_large},
          {"too_many_regions_in_view", :view_too_large}
        ] do
      assert {:error, ^reason} = ViewGraph.build(fixture_view(vectors, name), registry), name
    end
  end

  test "rejects invalid roots, missing nodes, multiple parents and detached cycles" do
    registry = registry(~w(zaq.group.stack))

    for nodes <- [
          [],
          [stack(0, [])],
          [stack(2, [])],
          [stack(1, []), stack(1, [])],
          [stack(1, [1])],
          [stack(1, [2])],
          [stack(1, [2, 3]), stack(2, [3]), stack(3, [])],
          [stack(1, []), stack(2, [])],
          [stack(1, []), stack(2, [3]), stack(3, [2])]
        ] do
      assert {:error, :invalid_graph} = ViewGraph.build(view(nodes), registry)
    end
  end

  test "requires a selected profile even when the incoming key is native" do
    assert {:ok, registry} = Registry.select([profile("zaq.group.stack")], [])
    assert {:error, :unsupported_renderer} = ViewGraph.build(view([stack(1, [])]), registry)
  end

  test "accepts the node, reference and region limits in a wide view" do
    registry = registry(~w(zaq.group.stack))
    child_ids = Enum.to_list(2..256)
    nodes = Enum.map(child_ids, &stack(&1, []))
    assert {:ok, _graph} = ViewGraph.build(view([stack(1, child_ids) | nodes]), registry)

    assert {:error, :view_too_large} =
             ViewGraph.build(view([stack(1, child_ids ++ [256]) | nodes]), registry)
  end

  property "depth counts from the root and ignores the order of the flat node list" do
    registry = registry(~w(zaq.group.stack))

    check all(depth <- integer(1..20), reversed? <- boolean()) do
      nodes =
        for node_id <- 1..depth do
          children = if node_id == depth, do: [], else: [node_id + 1]
          stack(node_id, children)
        end

      nodes = if reversed?, do: Enum.reverse(nodes), else: nodes

      case ViewGraph.build(view(nodes), registry) do
        {:ok, graph} ->
          assert depth <= 8
          assert graph.nodes[1].node == stack(1, if(depth == 1, do: [], else: [2]))

        {:error, :view_too_deep} ->
          assert depth > 8
      end
    end
  end

  defp registry(keys) do
    profiles = Enum.map(keys, &profile/1)
    assert {:ok, registry} = Registry.select(profiles, profiles)
    registry
  end

  defp profile(key), do: %UiVersionedKey{key: key, version: 1}
  defp view(nodes), do: %UiView{root_node_id: 1, nodes: nodes}

  defp stack(node_id, children) do
    %UiNode{
      node_id: node_id,
      renderer_key: "zaq.group.stack",
      regions: [%UiRegion{name: "body", child_ids: children}]
    }
  end

  defp fixture_view(vectors, name) do
    assert %{payload: {:ui_reply, %{outcome: {:view, view}}}} = Map.fetch!(vectors, name)
    view
  end
end
