defmodule Zaq.Engine.Extension.UI.ActionBindingsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.ProviderCatalog

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiActionArgument,
    UiActionBindings,
    UiActionSelector,
    UiActionTable,
    UiActionTrigger,
    UiArgument,
    UiBinding,
    UiFormValues,
    UiRegion,
    UiSelection,
    UiValue
  }

  alias Zaq.Engine.Extension.UI.{ActionBindings, Binding, Form, ViewGraph}

  @read "gateway.inventory.item.list"
  @write "gateway.inventory.item.register"
  @boolean %{"type" => "boolean"}
  @integer %{"type" => "integer"}
  @string %{"type" => "string"}
  @mode %{"type" => "string", "enum" => ["create", "adopt"]}

  setup do
    fields = %{
      "enabled" => value_binding(:UI_VALUE_KIND_BOOLEAN),
      "count" => value_binding(:UI_VALUE_KIND_INTEGER),
      "mode" => %Binding{
        protected?: false,
        wire: %UiBinding{
          value_kind: :UI_VALUE_KIND_SELECTION,
          max_selected: 1,
          options: [%UiArgument{id: "create"}, %UiArgument{id: "adopt"}]
        }
      }
    }

    graph = %ViewGraph{
      root_id: 1,
      nodes: %{
        1 => node("zaq.form.standard", :form, []),
        2 => node("zaq.button.primary", :button, []),
        3 =>
          node("zaq.table.native", :table, [
            %UiRegion{name: "header", child_ids: [4]},
            %UiRegion{name: "body", child_ids: []}
          ]),
        4 => node("zaq.group.table-row", :table_row, [%UiRegion{name: "cells", child_ids: [5]}])
      }
    }

    controls = %{
      "handle" => %{
        node_id: 2,
        form_id: 1,
        read_only?: false,
        control: %{action: :MUTATE, submit: :FORM_VALUES}
      }
    }

    wire = %UiActionBindings{
      provider_catalog_revision: 7,
      triggers: [
        %UiActionTrigger{
          control_node_id: 2,
          action: %UiActionSelector{key: @write, version: "1"},
          arguments:
            for(id <- ~w(enabled count mode), do: %UiActionArgument{binding_id: id, argument: id}),
          refresh_table_node_ids: [3]
        }
      ],
      tables: [
        %UiActionTable{
          table_node_id: 3,
          action: %UiActionSelector{key: @read, version: "1"},
          rows_property: "items",
          column_properties: ["name"],
          page_size: 2
        }
      ]
    }

    catalog = %ProviderCatalog{
      revision: 7,
      entries: %{
        @read => %{
          version: "1",
          access: :read_only,
          input_schema: object(%{"page_size" => @integer, "page_token" => @string}, []),
          output_schema:
            object(
              %{
                "items" => %{"type" => "array", "items" => object(%{"name" => @string}, ["name"])},
                "next_page_token" => @string
              },
              ["items"]
            )
        },
        @write => %{
          version: "1",
          access: :mutating,
          input_schema:
            object(
              %{"enabled" => @boolean, "count" => @integer, "mode" => @mode},
              ~w(enabled count mode)
            ),
          output_schema: object(%{}, [])
        }
      }
    }

    %{
      wire: wire,
      graph: graph,
      controls: controls,
      forms: %{1 => %Form{submit: :FORM_VALUES, bindings: fields}},
      snapshot: catalog
    }
  end

  test "keeps provider target identity independent of UI revision and access", ctx do
    entry = ctx.snapshot.entries[@write]
    identity = ProviderCatalog.target(@write, entry)

    assert identity == %{
             key: @write,
             version: "1",
             contract: ProviderCatalog.contract(entry)
           }

    assert {:ok, %{triggers: %{2 => %{target: target}}}} = validate(ctx)
    assert target == Map.merge(identity, %{catalog_revision: 7, access: :mutating})
    assert ProviderCatalog.target(@write, %{entry | access: :read_only}) == identity
  end

  property "only the submitted trigger maps unique issues, regardless of issue order" do
    check all(
            names <-
              uniq_list_of(string(:alphanumeric, min_length: 1), min_length: 2, max_length: 16)
          ) do
      mappings = Map.new(names, &{"field_" <> &1, &1})
      issues = for name <- Enum.reverse(names), do: %{argument: name, message: "Fix " <> name}
      assert {:ok, fields} = ActionBindings.field_outcomes(%{mappings: mappings}, issues)

      assert Enum.map(fields, &{&1.binding_id, &1.field_message}) ==
               Enum.map(issues, &{"field_" <> &1.argument, &1.message})

      for extra <- [hd(issues), %{argument: "field_" <> hd(names), message: "Wrong form"}] do
        assert :error = ActionBindings.field_outcomes(%{mappings: mappings}, [extra | issues])
      end
    end
  end

  test "retains false, zero and the exact option ID in the Action arguments", ctx do
    assert {:ok, %{triggers: %{2 => trigger}}} = validate(ctx)

    form = %UiFormValues{
      fields: [
        argument("enabled", {:boolean_value, false}),
        argument("count", {:integer_value, 0}),
        argument("mode", {:selection, %UiSelection{option_ids: ["adopt"]}})
      ]
    }

    assert {:ok, %{"enabled" => false, "count" => 0, "mode" => "adopt"}} =
             ActionBindings.arguments(trigger, {:values, form})

    invalid = %{
      form
      | fields:
          List.replace_at(
            form.fields,
            2,
            argument("mode", {:selection, %UiSelection{option_ids: ["Adopt"]}})
          )
    }

    assert {:error, :invalid_argument} = ActionBindings.arguments(trigger, {:values, invalid})
  end

  test "projects bounded ordered rows and retains opaque tokens server-side", ctx do
    assert {:ok, %{tables: %{3 => table}}} = validate(ctx)
    assert {:ok, %{"page_size" => 2}} = ActionBindings.page_arguments(table, nil)

    assert {:ok, %{"page_size" => 2, "page_token" => "next"}} =
             ActionBindings.page_arguments(table, "next")

    assert {:error, :invalid_argument} = ActionBindings.page_arguments(table, "")

    assert {:ok, %{rows: [["one"]], next_page_token: nil}} =
             ActionBindings.page(table, %{"items" => [%{"name" => "one"}]})

    assert {:ok, %{rows: [], next_page_token: "next"}} =
             ActionBindings.page(table, %{"items" => [], "next_page_token" => "next"})

    for result <- [
          %{"items" => List.duplicate(%{"name" => "one"}, 3)},
          %{"items" => [%{"name" => false}]},
          %{"items" => [], "next_page_token" => String.duplicate("x", 257)},
          %{"items" => [], "next_page_token" => nil}
        ] do
      assert {:error, :invalid_result} = ActionBindings.page(table, result)
    end
  end

  test "rejects cross-revision, unsafe read and out-of-scope descriptors atomically", ctx do
    [table] = ctx.wire.tables
    [trigger] = ctx.wire.triggers
    write = %UiActionSelector{key: @write, version: "1"}

    for wire <- [
          %{ctx.wire | provider_catalog_revision: 8},
          %{ctx.wire | tables: [%{table | action: write}]},
          %{ctx.wire | tables: [%{table | page_size: 33}]},
          %{ctx.wire | tables: [%{table | rows_property: "items.name"}]},
          %{ctx.wire | triggers: [%{trigger | refresh_table_node_ids: [3, 3]}]},
          %{ctx.wire | triggers: [%{trigger | refresh_table_node_ids: [2]}]},
          %{ctx.wire | triggers: [%{trigger | control_node_id: 999}]}
        ] do
      assert {:error, :invalid_action_bindings} = validate(%{ctx | wire: wire})
    end
  end

  defp validate(ctx),
    do: ActionBindings.validate(ctx.wire, ctx.graph, ctx.controls, ctx.forms, ctx.snapshot)

  defp value_binding(kind), do: %Binding{protected?: false, wire: %UiBinding{value_kind: kind}}
  defp argument(id, value), do: %UiArgument{id: id, value: %UiValue{value: value}}

  defp node(key, kind, regions),
    do: %{node: %{renderer_key: key, regions: regions}, profile: %{kind: kind, version: 1}}

  defp object(properties, required),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
end
