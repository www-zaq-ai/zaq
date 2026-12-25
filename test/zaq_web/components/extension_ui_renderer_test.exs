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

  property "signed integer inputs keep their exact precision" do
    view = form_view([field(2, "number", :UI_VALUE_KIND_INTEGER)])

    check all(number <- integer(-9_223_372_036_854_775_808..9_223_372_036_854_775_807)) do
      assert {:ok, %{fields: [%UiArgument{value: %UiValue{value: {:integer_value, ^number}}}]}} =
               Submission.values(view, 1, %{"2" => Integer.to_string(number)})
    end
  end

  test "native scalar controls encode decimal, epoch zero, plain dates and an off switch" do
    nodes = [
      field(2, "number", :UI_VALUE_KIND_NUMBER, initial: %UiValue{value: {:number_value, 0.0}}),
      field(3, "number", :UI_VALUE_KIND_UTC_SECONDS),
      field(4, "date", :UI_VALUE_KIND_DATE, initial: %UiValue{value: {:date_iso, "2024-02-29"}}),
      field(5, "switch", :UI_VALUE_KIND_BOOLEAN)
    ]

    view = form_view(nodes)
    rendered = html(view)

    assert [_] =
             Enum.to_list(LazyHTML.query(rendered, ~s(input[type=number][step=any][value="0.0"])))

    assert [_] = Enum.to_list(LazyHTML.query(rendered, ~s(input[type=date][value="2024-02-29"])))
    assert [_] = Enum.to_list(LazyHTML.query(rendered, ~s(input[name="fields[5]"][value=false])))

    assert {:ok, values} =
             Submission.values(view, 1, %{
               "2" => "-1.25",
               "3" => "0",
               "4" => "2024-02-29",
               "5" => "false"
             })

    assert Map.new(values.fields, &{&1.id, &1.value.value}) == %{
             "2" => {:number_value, -1.25},
             "3" => {:utc_seconds, 0},
             "4" => {:date_iso, "2024-02-29"},
             "5" => {:boolean_value, false}
           }

    assert {:ok, %{fields: []}} = Submission.values(view, 1, %{"2" => "", "3" => "", "4" => ""})
    assert :error = Submission.values(view, 1, %{"2" => "1,25"})
    assert :error = Submission.values(view, 1, %{"2" => "1.25junk"})
    assert :error = Submission.values(view, 1, %{"3" => "0.5"})
    assert :error = Submission.values(view, 1, %{"4" => "2023-02-29"})
  end

  test "selects reuse option IDs and multiselect distinguishes absent from empty" do
    options =
      for id <- ~w(low high) do
        %UiArgument{id: id, value: %UiValue{value: {:string_value, String.capitalize(id)}}}
      end

    view =
      form_view([
        field(2, "select", :UI_VALUE_KIND_SELECTION, options: options, max_selected: 1),
        field(3, "searchable-select", :UI_VALUE_KIND_SELECTION,
          options: options,
          max_selected: 1
        ),
        field(4, "multiselect", :UI_VALUE_KIND_SELECTION, options: options, max_selected: 2)
      ])

    rendered = html(view)
    assert Enum.count(LazyHTML.query(rendered, "[data-select-option='Low']")) == 2
    assert Enum.count(LazyHTML.query(rendered, "select[multiple] option")) == 2
    assert {:ok, %{fields: []}} = Submission.values(view, 1, %{})

    assert {:ok, %{fields: [%UiArgument{value: %UiValue{value: {:selection, %UiSelection{}}}}]}} =
             Submission.values(view, 1, %{"4" => [""]})

    assert {:ok, values} =
             Submission.values(view, 1, %{"2" => "low", "3" => "low", "4" => ["", "low", "high"]})

    assert Map.new(values.fields, fn %{id: id, value: %{value: {:selection, selection}}} ->
             {id, selection.option_ids}
           end) == %{"2" => ["low"], "3" => ["low"], "4" => ["low", "high"]}

    assert :error = Submission.values(view, 1, %{"4" => ["", ""]})
    assert :error = Submission.values(view, 1, %{"4" => %{"0" => "high"}})
  end

  test "text protection follows the selected exact profile and never accepts defaults" do
    fields = [
      field(2, "text", :UI_VALUE_KIND_STRING, confidential: true),
      field(3, "textarea", :UI_VALUE_KIND_STRING, confidential: true)
    ]

    protected_versions = %{"zaq.field.text" => 2, "zaq.field.textarea" => 2}
    offers = Renderer.offers()
    protected_catalog = catalog(offers, protected_versions)
    root = %UiNode{node_id: 1, renderer_key: "zaq.form.standard", regions: [body([2, 3])]}

    assert {:error, :invalid_binding} =
             View.validate(wire([root | fields]), catalog(offers), "inventory", :editable, [])

    [password, textarea] = fields
    initial = %UiValue{value: {:string_value, "forbidden default"}}

    assert {:error, :invalid_binding} =
             View.validate(
               wire([root, password, put_in(textarea.binding.initial, initial)]),
               protected_catalog,
               "inventory",
               :editable,
               []
             )

    assert {:ok, view} =
             View.validate(wire([root | fields]), protected_catalog, "inventory", :editable, [])

    rendered = html(view)

    assert Enum.count(
             LazyHTML.query(rendered, ~s(input[type=password][name="protected_secret[2]"]))
           ) == 1

    assert Enum.count(LazyHTML.query(rendered, ~s(textarea[name="protected_secret[3]"]))) == 1
    assert Enum.empty?(LazyHTML.query(rendered, ~s([name^="fields["])))

    bytes = " a\u0301 é \n"

    assert {:ok, %{fields: [], protected_text: [payload]}} =
             Submission.values(view, 1, %{}, %{"3" => bytes})

    assert %UiPayload{binding_id: "3", kind: :PAYLOAD_KIND_PROTECTED_TEXT, data: ^bytes} = payload
    assert :error = Submission.values(view, 1, %{"3" => bytes})

    ordinary = [password, textarea] |> Enum.map(&put_in(&1.binding.confidential, false))

    for selected <- [catalog(offers), protected_catalog] do
      assert {:ok, view} =
               View.validate(wire([root | ordinary]), selected, "inventory", :editable, [])

      assert Enum.count(LazyHTML.query(html(view), ~s(textarea[name="fields[3]"]))) == 1

      assert {:ok, %{fields: [%UiArgument{value: %UiValue{value: {:string_value, ""}}}]}} =
               Submission.values(view, 1, %{"3" => ""})

      assert :error = Submission.values(view, 1, %{}, %{"3" => bytes})
    end
  end

  test "offers include exact versions for file, accordion and both text profiles" do
    offers = Renderer.offers()
    assert %UiVersionedKey{key: "zaq.group.accordion", version: 1} in offers
    assert %UiVersionedKey{key: "zaq.field.file", version: 1} in offers

    {text, other} = Enum.split_with(offers, &(&1.key in ~w(zaq.field.text zaq.field.textarea)))

    assert Enum.group_by(text, & &1.key, & &1.version) == %{
             "zaq.field.text" => [1, 2],
             "zaq.field.textarea" => [1, 2]
           }

    assert Enum.all?(other, &(&1.version == 1))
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

  defp form_view(fields) do
    root = %UiNode{
      node_id: 1,
      renderer_key: "zaq.form.standard",
      regions: [body(Enum.map(fields, & &1.node_id))]
    }

    assert {:ok, view} =
             View.validate(
               wire([root | fields]),
               catalog(Renderer.offers()),
               "inventory",
               :editable,
               []
             )

    view
  end

  defp field(id, renderer, kind, opts \\ []) do
    binding = [id: Integer.to_string(id), role: :BINDING_ROLE_VALUE_INPUT, value_kind: kind]

    %UiNode{
      node_id: id,
      renderer_key: "zaq.field.#{renderer}",
      content: %UiContent{label: "Field #{id}"},
      binding: struct!(UiBinding, binding ++ opts)
    }
  end

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp catalog(offers, overrides \\ %{}) do
    manifest = %UiManifest{
      manifest_revision: "manifest",
      providers: [%UiProvider{provider_id: "inventory"}],
      selected_renderers: Enum.filter(offers, &(&1.version == Map.get(overrides, &1.key, 1)))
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
