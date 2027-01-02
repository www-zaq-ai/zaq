defmodule Zaq.Engine.Extension.UI.ViewTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiActionBindings
  alias Zaq.Engine.Extension.UI.{Catalog, View}
  alias Zaq.ExtensionGateway.UIVectors

  @provider "example.inventory"
  @placement [sections: ["system"], icons: ["settings"]]
  @options [file_extensions: [".zaqlic"]]
  @valid ~w(history_twenty_rows history_empty_body scalar_form file_form grid_summary
    grid_default grid_4 local_accordion editable_drawer_authorized_context
    divider_ignored_retired_display display_utc_upper_boundary bounded_form checkbox_same_data
    named_link radio_same_data replacement_applied searchable_form)
  @invalid ~w(history_column_mismatch history_wrapped_mutation file_form_mixed_fields
    link_forbidden_empty_control divider_forbidden_empty_content accordion_forbidden_control
    row_forbidden_columns selection_in_display display_utc_overflow
    icon_missing_label duplicate_binding grid_0 grid_1 grid_5)
  @read_only ~w(dashboard_read_only table_drawer_read_only)
  @read_only_invalid ~w(table_drawer_nested_form dashboard_replacement_nested_control
    table_drawer_replacement_nested_control nested_readonly_drawer)

  setup_all do
    vectors =
      UIVectors.load(
        ~w(discover manifest) ++ @valid ++ @invalid ++ @read_only ++ @read_only_invalid
      )

    %{payload: {:ui_request, %{operation: {:discover, discover}}}} = vectors["discover"]
    %{payload: {:ui_reply, %{outcome: {:manifest, manifest}}}} = vectors["manifest"]
    # Drawer vectors use the offered card profile, which the sample manifest does not select.
    card = Enum.find(discover.renderer_offers, &(&1.key == "zaq.group.card"))
    manifest = %{manifest | selected_renderers: [card | manifest.selected_renderers]}
    assert {:ok, catalog} = Catalog.validate(manifest, discover, @placement)
    %{vectors: vectors, catalog: catalog}
  end

  test "accepts the peer's allowed compositions without flattening native region boundaries",
       %{vectors: vectors, catalog: catalog} do
    for name <- @valid do
      validated = View.validate(wire_view(vectors, name), catalog, @provider, :editable, @options)
      assert match?({:ok, %View{}}, validated), "#{name}: #{inspect(validated, limit: 3)}"
    end
  end

  test "every offered profile rejects an out-of-profile or invalid grid count", %{
    vectors: vectors,
    catalog: catalog
  } do
    by_renderer =
      for name <- @valid, view = wire_view(vectors, name), node <- view.nodes, reduce: %{} do
        samples -> Map.put_new(samples, node.renderer_key, {view, node.node_id})
      end

    %{payload: {:ui_request, %{operation: {:discover, discover}}}} = vectors["discover"]
    assert MapSet.new(Map.keys(by_renderer)) == MapSet.new(discover.renderer_offers, & &1.key)

    for {renderer, {view, node_id}} <- by_renderer do
      nodes =
        Enum.map(view.nodes, fn
          %{node_id: ^node_id} = node -> %{node | grid_columns: 0}
          node -> node
        end)

      assert {:error, :forbidden_capability} =
               View.validate(%{view | nodes: nodes}, catalog, @provider, :editable, @options),
             renderer
    end
  end

  test "rejects a malformed descendant before any part of the view becomes eligible",
       %{vectors: vectors, catalog: catalog} do
    for name <- @invalid do
      assert {:error, _reason} =
               View.validate(wire_view(vectors, name), catalog, @provider, :editable, @options),
             name
    end
  end

  test "an unsupported action binding cannot fall back to an ordinary UI control", %{
    vectors: vectors,
    catalog: catalog
  } do
    wire = wire_view(vectors, "scalar_form")

    assert {:error, :forbidden_capability} =
             View.validate(
               %{wire | action_bindings: %UiActionBindings{provider_catalog_revision: 7}},
               catalog,
               @provider,
               :editable,
               @options
             )
  end

  test "inherits read-only policy in nested views instead of relying on renderer style",
       %{vectors: vectors, catalog: catalog} do
    for name <- @read_only do
      validated =
        View.validate(wire_view(vectors, name), catalog, @provider, :read_only, @options)

      assert match?({:ok, %View{}}, validated), "#{name}: #{inspect(validated, limit: 3)}"
    end

    for name <- @read_only_invalid do
      assert {:error, :read_only_violation} =
               View.validate(wire_view(vectors, name), catalog, @provider, :read_only, @options),
             name
    end
  end

  test "indexes controls with the form and read-only state of their actual owner",
       %{vectors: vectors, catalog: catalog} do
    wire = wire_view(vectors, "scalar_form")

    assert {:ok, %{forms: forms, controls: controls}} =
             View.validate(wire, catalog, @provider, :editable, @options)

    assert %{submit: :FORM_VALUES, bindings: %{"active" => _, "password" => password}} =
             Map.fetch!(forms, wire.root_node_id)

    assert password.protected?

    assert [%{form_id: form_id, read_only?: false, control: %{submit: :FORM_VALUES}}] =
             Map.values(controls)

    assert form_id == wire.root_node_id

    assert {:ok, table} =
             View.validate(
               wire_view(vectors, "history_twenty_rows"),
               catalog,
               @provider,
               :editable,
               @options
             )

    assert map_size(table.controls) == 21

    assert Enum.all?(table.controls, fn
             {_handle, %{form_id: nil, read_only?: true, control: %{action: :READ}}} -> true
             _entry -> false
           end)
  end

  defp wire_view(vectors, name) do
    assert %{payload: {:ui_reply, %{outcome: {kind, view}}}} = Map.fetch!(vectors, name)
    assert kind in [:view, :replacement]
    view
  end
end
