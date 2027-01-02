defmodule Zaq.Engine.Extension.UI.NativeProfileTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiBinding,
    UiContent,
    UiControl,
    UiDiscover,
    UiManifest,
    UiNode,
    UiOutcome,
    UiProvider,
    UiRegion,
    UiValue,
    UiVersionedKey,
    UiView
  }

  alias Zaq.Engine.Extension.UI.{Catalog, Reply, Scopes, View}

  @provider "example.native"
  @legacy ~w(group.stack group.table-row group.pagination display.heading display.text
    display.badge button.secondary)
  @native ~w(group.master-detail group.card-muted group.key-value-stacked
    display.heading-secondary display.heading-minor display.datetime-seconds table.compact
    button.ghost button.read-select button.read-selected button.disabled field.file-picker
    form.inline-file display.metric-value group.summary-card group.upsell-card group.receipted
    display.result-ref)

  test "requires an exact offer for each additive key and leaves existing profiles available" do
    assert {:ok, _catalog} = catalog()
    [missing | _] = offered(@native)
    assert {:error, :invalid_renderer_selection} = catalog(offered(@legacy), [missing])
    assert {:error, :invalid_renderer_offer} = catalog([%{missing | version: 2}], [])
  end

  test "accepts passive inline details and typed code values without granting new authority" do
    nodes = master_detail()
    assert {:ok, %View{controls: %{}, forms: %{}}} = validate(nodes)

    both_details = %UiRegion{name: "detail", child_ids: [7]}

    assert {:error, _} =
             nodes
             |> update(1, &%{&1 | regions: &1.regions ++ [both_details]})
             |> Kernel.++([
               node(7, "group.card-muted", regions: regions(body: [8])),
               text(8, "Other")
             ])
             |> validate()

    assert {:error, :invalid_composition} =
             nodes
             |> update(
               6,
               &%{
                 &1
                 | renderer_key: "zaq.display.datetime-seconds",
                   content: %UiContent{
                     label: "Starts",
                     value: %UiValue{value: {:utc_seconds, 0}}
                   }
               }
             )
             |> validate()

    assert {:error, _} =
             nodes
             |> update(
               6,
               &%{
                 &1
                 | renderer_key: "zaq.button.secondary",
                   content: label("Update"),
                   control: control(:MUTATE, :NO_SUBMISSION, "unsafe")
               }
             )
             |> validate()
  end

  test "compact selection remains read-only, scoped to a row, and unique per table" do
    nodes = compact_table()
    assert {:ok, %View{controls: controls}} = validate(nodes)
    assert %{read_only?: true, control: %{action: :READ}} = controls["selection"]

    assert {:error, :invalid_composition} =
             nodes
             |> update(8, &%{&1 | renderer_key: "zaq.button.read-selected"})
             |> validate()

    assert {:error, _} =
             nodes
             |> update(6, &%{&1 | control: control(:MUTATE, :NO_SUBMISSION, "selection")})
             |> validate()

    assert {:error, :invalid_content} =
             nodes
             |> update(6, &%{&1 | content: label("Select")})
             |> validate()
  end

  test "an inert action never gets a handle and cannot satisfy an inline file form" do
    nodes = [
      node(1, "group.master-detail", regions: regions(master: [2])),
      node(2, "group.card-muted", regions: regions(header: [3, 4], body: [5])),
      node(3, "display.heading", content: %UiContent{text: "History"}),
      node(4, "button.disabled", content: label("Fetch")),
      text(5, "No items")
    ]

    assert {:ok, %View{controls: %{}}} = validate(nodes)

    assert {:error, :forbidden_capability} =
             nodes
             |> update(4, &%{&1 | control: control(:READ, :NO_SUBMISSION, "inert")})
             |> validate()

    assert {:ok, %View{forms: %{1 => _}}} = validate(inline_file())
    assert {:error, :read_only_violation} = validate(inline_file(), :read_only)

    assert {:error, :invalid_binding} =
             inline_file()
             |> update(2, &%{&1 | binding: %{&1.binding | required: false}})
             |> validate()
  end

  test "the Dashboard options are passive and use typed metric values" do
    nodes = [
      node(1, "group.summary-card",
        content: label("Active"),
        regions: regions(identifier: [2], metrics: [3])
      ),
      text(2, "verified-id"),
      node(3, "display.metric-value", content: scalar("Days", {:integer_value, 0}, :ERROR))
    ]

    assert {:ok, %View{controls: %{}}} = validate(nodes, :read_only)

    assert {:error, :invalid_content} =
             nodes
             |> update(3, &%{&1 | content: scalar("Days", {:string_value, "0"})})
             |> validate(:read_only)
  end

  test "result references decorate only the authorized replacement and preserve item order" do
    nodes = [
      node(1, "group.receipted", regions: regions(body: [2], results: [3, 4])),
      text(2, "Refreshing history"),
      node(3, "display.result-ref", content: scalar("verified-id", {:integer_value, 1})),
      node(4, "display.result-ref", content: scalar(nil, {:integer_value, 2}))
    ]

    items = [
      %UiOutcome{ordinal: 1, item_status: :ITEM_STATUS_APPLIED},
      %UiOutcome{ordinal: 2, item_status: :ITEM_STATUS_INVALID}
    ]

    receipt = %{status: :MUTATION_STATUS_PARTIAL, items: items}
    assert {:error, :invalid_composition} = validate(nodes)

    assert {:ok, %View{result_labels: %{1 => "verified-id"}}} =
             validate(nodes, :editable, receipt: receipt, submit: :NO_SUBMISSION)

    assert {:error, :invalid_composition} =
             validate(nodes, :editable,
               receipt: %{receipt | items: Enum.reverse(items)},
               submit: :NO_SUBMISSION
             )

    assert {:error, :invalid_composition} =
             validate(nodes, :editable, receipt: receipt, submit: :FORM_FILE)
  end

  test "a mismatched decoration cannot discard an authorized receipt or unspend the mutation" do
    owner = {1, "session", nil}
    context = {1, 0}

    scope = %{
      context: context,
      provider: @provider,
      operator_scope: "operator",
      mode: :editable,
      surface: :contribution,
      view_options: []
    }

    nodes = [
      node(1, "button.secondary",
        content: label("Update"),
        control: control(:MUTATE, :NO_SUBMISSION, "mutation")
      )
    ]

    assert {:ok, view} = validate(nodes)
    assert {:ok, catalog} = catalog()
    {{:ok, %{instance: instance}}, scopes} = Scopes.open(%{}, owner, scope, view)

    {{:ok, token, ^context, :interact_mutation, _, _}, scopes} =
      Scopes.reserve(scopes, owner, instance, {:node, 1}, nil, self())

    receipt = %{
      status: :MUTATION_STATUS_APPLIED,
      items: [%UiOutcome{ordinal: 1, item_status: :ITEM_STATUS_APPLIED}]
    }

    replacement =
      wire([
        node(1, "group.receipted", regions: regions(body: [2], results: [3])),
        text(2, "Refreshing"),
        node(3, "display.result-ref", content: scalar("wrong-result", {:integer_value, 2}))
      ])

    reply = %Reply{receipt: receipt, effect: {:replacement, replacement}}

    assert {{:ok, %Reply{receipt: ^receipt, effect: nil}}, scopes} =
             Scopes.complete(scopes, owner, instance, token, {:ok, reply}, catalog, nil)

    assert {{:error, :stale}, ^scopes} =
             Scopes.reserve(scopes, owner, instance, {:node, 1}, nil, self())
  end

  property "decorations cannot reorder any bounded sequence of authoritative outcomes" do
    check all(count <- integer(2..16)) do
      nodes = [
        node(1, "group.receipted",
          regions: regions(body: [2], results: Enum.to_list(3..(count + 2)))
        ),
        text(2, "Refreshing")
      ]

      refs =
        for ordinal <- 1..count do
          node(ordinal + 2, "display.result-ref",
            content: scalar("item-#{ordinal}", {:integer_value, ordinal})
          )
        end

      outcomes =
        for ordinal <- 1..count do
          %UiOutcome{ordinal: ordinal, item_status: :ITEM_STATUS_UNCHANGED}
        end

      receipt = %{status: :MUTATION_STATUS_UNCHANGED, items: outcomes}
      options = [receipt: receipt, submit: :NO_SUBMISSION]

      assert {:ok, %View{result_labels: labels}} = validate(nodes ++ refs, :editable, options)
      assert map_size(labels) == count

      reordered =
        update(nodes, 1, fn root ->
          %{root | regions: regions(body: [2], results: Enum.to_list((count + 2)..3//-1))}
        end)

      assert {:error, :invalid_composition} = validate(reordered ++ refs, :editable, options)
    end
  end

  defp master_detail do
    [
      node(1, "group.master-detail", regions: regions(master: [2], "detail-first": [3])),
      node(2, "group.card-muted", regions: regions(body: [4])),
      node(3, "group.card-muted", regions: regions(body: [5])),
      text(4, "History"),
      node(5, "group.key-value-stacked", regions: regions(code: [6])),
      node(6, "display.text", content: scalar("Enabled", {:boolean_value, false}))
    ]
  end

  defp compact_table do
    [
      node(1, "table.compact", regions: regions(header: [2], body: [4, 7])),
      node(2, "group.table-row", regions: regions(cells: [3])),
      text(3, "Identifier"),
      node(4, "group.table-row", regions: regions(cells: [5])),
      node(5, "group.stack", regions: regions(body: [6])),
      node(6, "button.read-selected",
        content: %UiContent{label: "View", hint: "View current item"},
        control: control(:READ, :NO_SUBMISSION, "selection")
      ),
      node(7, "group.table-row", regions: regions(cells: [8])),
      node(8, "button.read-select",
        content: %UiContent{label: "View", hint: "View upcoming item"},
        control: control(:READ, :NO_SUBMISSION, "other")
      )
    ]
  end

  defp inline_file do
    [
      node(1, "form.inline-file", regions: regions(body: [2, 3])),
      node(2, "field.file-picker",
        content: label("Select file"),
        binding: %UiBinding{
          id: "file",
          role: :BINDING_ROLE_FILE_INPUT,
          extension: ".zaqlic",
          max_bytes: 32_768,
          required: true
        }
      ),
      node(3, "button.secondary",
        content: label("Submit"),
        control: control(:MUTATE, :FORM_FILE, "upload")
      )
    ]
  end

  defp validate(nodes, mode \\ :editable, options \\ []) do
    assert {:ok, catalog} = catalog()

    View.validate(
      wire(nodes),
      catalog,
      @provider,
      mode,
      Keyword.put(options, :file_extensions, [".zaqlic"])
    )
  end

  defp wire(nodes) do
    %UiView{
      manifest_revision: "manifest",
      view_handle: "view",
      view_revision: "revision",
      root_node_id: 1,
      nodes: nodes
    }
  end

  defp catalog(offers \\ offered(@legacy ++ @native), selections \\ offered(@legacy ++ @native)) do
    Catalog.validate(
      %UiManifest{
        manifest_revision: "manifest",
        selected_renderers: selections,
        providers: [%UiProvider{provider_id: @provider}]
      },
      %UiDiscover{renderer_offers: offers},
      []
    )
  end

  defp offered(keys), do: Enum.map(keys, &%UiVersionedKey{key: "zaq." <> &1, version: 1})

  defp node(id, key, fields),
    do: struct!(UiNode, [node_id: id, renderer_key: "zaq." <> key] ++ fields)

  defp regions(fields),
    do: Enum.map(fields, fn {name, ids} -> %UiRegion{name: to_string(name), child_ids: ids} end)

  defp update(nodes, id, update),
    do: Enum.map(nodes, fn node -> if node.node_id == id, do: update.(node), else: node end)

  defp text(id, value), do: node(id, "display.text", content: %UiContent{text: value})
  defp label(label), do: %UiContent{label: label}

  defp scalar(label, value, tone \\ nil),
    do: %UiContent{label: label, value: %UiValue{value: value}, tone: tone}

  defp control(action, submit, handle),
    do: %UiControl{action: action, submit: submit, control_handle: handle}
end
