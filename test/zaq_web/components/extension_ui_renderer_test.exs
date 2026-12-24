defmodule ZaqWeb.Components.ExtensionUIRendererTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiArgument,
    UiBinding,
    UiContent,
    UiDiscover,
    UiManifest,
    UiNode,
    UiPayload,
    UiProvider,
    UiRegion,
    UiSelection,
    UiValue,
    UiVersionedKey,
    UiView
  }

  alias Zaq.Engine.Extension.UI.{Catalog, View}
  alias ZaqWeb.Components.ExtensionUI.{Renderer, Submission}

  property "named regions preserve order and escape content under different native wrappers" do
    catalog = catalog(Renderer.offers())

    check all(suffix <- integer()) do
      unsafe = "<a href=\"javascript:alert(1)\">inventory #{suffix}</a>"

      for wrapper <- ["zaq.group.row", "zaq.group.card"] do
        nodes = [
          %UiNode{node_id: 1, renderer_key: wrapper, regions: [body([4, 2, 3])]},
          display(2, %UiContent{value: %UiValue{value: {:boolean_value, false}}}),
          display(3, %UiContent{value: %UiValue{value: {:integer_value, 0}}}),
          display(4, %UiContent{text: unsafe})
        ]

        assert {:ok, view} = View.validate(wire(nodes), catalog, "inventory", :editable, [])
        html = html(view)
        assert Enum.empty?(LazyHTML.query(html, "a"))
        assert text(html, "#preview-node-4") == unsafe

        assert html |> LazyHTML.query("span[id]") |> LazyHTML.attribute("id") ==
                 ~w(preview-node-4 preview-node-2 preview-node-3)

        assert text(html, "#preview-node-2") == "No"
        assert text(html, "#preview-node-3") == "0"
      end
    end
  end

  test "radio and segmented radio share a binding while sibling forms cannot supply its field" do
    catalog = catalog(Renderer.offers())

    binding = %UiBinding{
      id: "visibility",
      role: :BINDING_ROLE_VALUE_INPUT,
      value_kind: :UI_VALUE_KIND_SELECTION,
      max_selected: 1,
      initial: %UiValue{value: {:selection, %UiSelection{option_ids: ["low"]}}},
      options: [%UiArgument{id: "low", value: %UiValue{value: {:string_value, "Low stock"}}}]
    }

    nodes = [
      %UiNode{node_id: 1, renderer_key: "zaq.group.stack", regions: [body([2, 3])]},
      %UiNode{node_id: 2, renderer_key: "zaq.form.standard", regions: [body([4])]},
      %UiNode{node_id: 3, renderer_key: "zaq.form.standard", regions: [body([5])]},
      %UiNode{
        node_id: 4,
        renderer_key: "zaq.field.radio",
        binding: binding,
        content: %UiContent{label: "Visibility"}
      },
      %UiNode{
        node_id: 5,
        renderer_key: "zaq.field.segmented-radio",
        binding: binding,
        content: %UiContent{label: "Visibility"}
      }
    ]

    assert {:ok, view} = View.validate(wire(nodes), catalog, "inventory", :editable, [])
    html = html(view)

    assert Enum.count(LazyHTML.query(html, "#preview-node-2 input[name='fields[4]'][checked]")) ==
             1

    assert Enum.count(
             LazyHTML.query(
               html,
               "#preview-node-3 .zaq-toggle-group input[name='fields[5]'][checked]"
             )
           ) == 1

    assert {:ok, values} = Submission.values(view, 2, %{"4" => "low"})
    assert {:ok, ^values} = Submission.values(view, 3, %{"5" => "low"})
    assert :error = Submission.values(view, 2, %{"5" => "low"})
  end

  test "unoffered renderers and malformed regions cannot expose partial markup" do
    catalog = catalog(Renderer.offers())

    heading = %UiNode{
      node_id: 2,
      renderer_key: "zaq.display.heading",
      content: %UiContent{text: "Inventory"}
    }

    for {wrapper, regions, error} <- [
          {"zaq.group.stack", [], :invalid_region},
          {"zaq.group.stack", [body([2]), %UiRegion{name: "unknown", child_ids: []}],
           :invalid_region},
          {"example.unknown", [body([2])], :unsupported_renderer}
        ] do
      root = %UiNode{node_id: 1, renderer_key: wrapper, regions: regions}

      assert {:error, ^error} =
               View.validate(wire([root, heading]), catalog, "inventory", :editable, [])
    end
  end

  test "protected text preserves explicit empty and UTF-8 bytes in a separate submission channel" do
    catalog = catalog(Renderer.offers())

    nodes = [
      %UiNode{node_id: 1, renderer_key: "zaq.form.standard", regions: [body([2])]},
      %UiNode{
        node_id: 2,
        renderer_key: "zaq.field.password",
        content: %UiContent{label: "Access value"},
        binding: %UiBinding{
          id: "access",
          value_kind: :UI_VALUE_KIND_STRING,
          role: :BINDING_ROLE_VALUE_INPUT,
          confidential: true
        }
      }
    ]

    assert {:ok, view} = View.validate(wire(nodes), catalog, "inventory", :editable, [])
    assert {:ok, %{fields: [], protected_text: []}} = Submission.values(view, 1, %{})

    for value <- ["", " a\u0301 é \t"] do
      assert {:ok,
              %{
                fields: [],
                protected_text: [
                  %UiPayload{
                    binding_id: "access",
                    kind: :PAYLOAD_KIND_PROTECTED_TEXT,
                    data: ^value
                  }
                ]
              }} = Submission.values(view, 1, %{}, %{"2" => value})
    end

    assert :error = Submission.values(view, 1, %{"2" => "ordinary"}, %{"2" => "protected"})
    assert :error = Submission.values(view, 1, %{}, %{"2" => <<0xFF>>})
    assert :error = Submission.values(view, 1, %{}, %{"2" => String.duplicate("x", 4097)})
  end

  test "offers include the exact file and accordion profiles and exclude text profiles" do
    offers = Renderer.offers()
    assert %UiVersionedKey{key: "zaq.group.accordion", version: 1} in offers
    assert %UiVersionedKey{key: "zaq.field.file", version: 1} in offers

    refute Enum.any?(offers, fn offer ->
             offer.version != 1 or offer.key in ~w(zaq.field.text zaq.field.textarea)
           end)
  end

  defp html(view) do
    render_component(&Renderer.graph/1,
      view: view,
      id: "preview",
      target: "#extension",
      token: "view"
    )
    |> LazyHTML.from_fragment()
  end

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp catalog(offers) do
    manifest = %UiManifest{
      manifest_revision: "manifest",
      providers: [%UiProvider{provider_id: "inventory"}],
      selected_renderers: offers
    }

    assert {:ok, catalog} = Catalog.validate(manifest, %UiDiscover{renderer_offers: offers}, [])
    catalog
  end

  defp wire(nodes) do
    %UiView{
      root_node_id: 1,
      nodes: nodes,
      manifest_revision: "manifest",
      view_revision: "view",
      view_handle: "view-handle"
    }
  end

  defp body(ids), do: %UiRegion{name: "body", child_ids: ids}

  defp display(id, content),
    do: %UiNode{node_id: id, renderer_key: "zaq.display.text", content: content}
end
