defmodule ZaqWeb.Components.ExtensionUIPageRouteTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiBinding,
    UiDeclaration,
    UiDiscover,
    UiManifest,
    UiProvider
  }

  alias Zaq.Engine.Extension.UI.Catalog
  alias ZaqWeb.Components.ExtensionUI.PageRoute

  property "typed links round-trip signed integers and booleans through a local URL" do
    catalog =
      catalog("reports", [
        parameter("id", :UI_VALUE_KIND_INTEGER),
        parameter("visible", :UI_VALUE_KIND_BOOLEAN)
      ])

    params = %{"provider" => "example.analytics", "path" => ["reports"]}

    check all(
            id <- integer(-9_223_372_036_854_775_808..9_223_372_036_854_775_807),
            visible <- boolean()
          ) do
      assert {:ok, "Reports", target} =
               PageRoute.resolve(catalog, params, "id=#{id}&visible=#{visible}")

      assert Map.new(target.parameters, &{&1.id, &1.value.value}) == %{
               "id" => {:integer_value, id},
               "visible" => {:boolean_value, visible}
             }

      assert {:ok, "/bo/extensions/example.analytics/reports?" <> query} = PageRoute.path(target)
      assert {:ok, "Reports", ^target} = PageRoute.resolve(catalog, params, query)
    end
  end

  test "a declaration with one required scalar accepts an unambiguous positional segment" do
    catalog = catalog("reports", [parameter("id", :UI_VALUE_KIND_INTEGER)])
    params = %{"provider" => "example.analytics", "path" => ["reports", "0"]}

    assert {:ok, "Reports", %{parameters: [%{id: "id", value: %{value: {:integer_value, 0}}}]}} =
             PageRoute.resolve(catalog, params, nil)

    assert :error = PageRoute.resolve(catalog, params, "id=1")
    assert :error = PageRoute.resolve(catalog, %{params | "path" => ["reports", "0", "1"]}, nil)
  end

  test "missing, duplicated, undeclared and malformed parameters cannot name a target" do
    catalog = catalog("reports", [parameter("filter", :UI_VALUE_KIND_STRING)])
    params = %{"provider" => "example.analytics", "path" => ["reports"]}

    assert {:ok, "Reports", %{parameters: [%{value: %{value: {:string_value, ""}}}]}} =
             PageRoute.resolve(catalog, params, "filter=")

    for query <- [
          nil,
          "filter=a&filter=b",
          "filter=a&%66ilter=b",
          "filter=%2g",
          "filter=%FF",
          "filter=a&control=mutate",
          "filter=a&secret[0]=x",
          "filter=" <> String.duplicate("x", 8192)
        ] do
      assert :error = PageRoute.resolve(catalog, params, query)
    end

    assert :error =
             PageRoute.resolve(catalog, %{params | "provider" => "example.other"}, "filter=a")
  end

  property "path separators and traversal cannot escape a registered page" do
    catalog = catalog("reports", [parameter("filter", :UI_VALUE_KIND_STRING)])

    check all(
            left <- string(:alphanumeric, max_length: 12),
            right <- string(:alphanumeric, max_length: 12)
          ) do
      for segment <- [
            ".",
            "..",
            left <> "/" <> right,
            left <> "\\" <> right,
            left <> "%2F" <> right
          ] do
        params = %{"provider" => "example.analytics", "path" => ["reports", segment]}
        assert :error = PageRoute.resolve(catalog, params, nil)
      end
    end
  end

  defp catalog(id, parameters) do
    declaration = %UiDeclaration{
      id: id,
      title: "Reports",
      role: :DECLARATION_ROLE_PAGE,
      parameters: parameters
    }

    manifest = %UiManifest{
      manifest_revision: "pages",
      providers: [%UiProvider{provider_id: "example.analytics", declarations: [declaration]}]
    }

    assert {:ok, catalog} = Catalog.validate(manifest, %UiDiscover{}, [])
    catalog
  end

  defp parameter(id, kind) do
    %UiBinding{id: id, role: :BINDING_ROLE_PARAMETER, value_kind: kind, required: true}
  end
end
