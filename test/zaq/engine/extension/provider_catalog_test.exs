defmodule Zaq.Engine.Extension.ProviderCatalogTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.ProviderCatalog

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionMetadata,
    ExternalPermission,
    GatewayActionCatalog
  }

  @read "gateway.test.read"
  @schema ~s({"type":"object","properties":{},"required":[],"additionalProperties":false})

  test "only an empty standby snapshot can be non-authoritative" do
    standby = %GatewayActionCatalog{revision: 1}
    assert {:ok, %ProviderCatalog{authoritative?: false}} = replace(standby)

    assert {:error, :invalid_envelope} = replace(%{standby | permissions: [permission(@read)]})
    assert {:error, :invalid_envelope} = replace(%{standby | actions: [action([])]})
  end

  test "rejects a snapshot if any definition or link is invalid" do
    read = permission(@read)
    wire = snapshot([read], [action([@read])])

    for invalid <- [
          %{wire | permissions: [read, read]},
          %{wire | permissions: [read, permission("native.test.read")]},
          %{wire | permissions: [read, %{permission("gateway.test.write") | label: "\u0085"}]},
          %{wire | permissions: [%{read | description: String.duplicate("é", 257)}]},
          %{wire | permissions: []},
          %{wire | actions: [action([@read, @read])]},
          %{wire | actions: [action([@read, "gateway.test.missing"])]}
        ] do
      assert {:error, :invalid_envelope} = replace(invalid)
    end
  end

  test "bounds the number of declarations and links independently" do
    permissions = for id <- 1..65, do: permission("gateway.test.p#{id}")
    assert {:error, :resource_exhausted} = replace(snapshot(permissions, []))

    [too_many, max] = for count <- [17, 16], do: Enum.map(Enum.take(permissions, count), & &1.key)
    permissions = Enum.take(permissions, 64)

    assert {:error, :invalid_envelope} = replace(snapshot(permissions, [action(too_many)]))

    assert {:ok, %ProviderCatalog{permissions: definitions}} =
             replace(snapshot(permissions, [action(max)]))

    assert map_size(definitions) == 64
  end

  property "changing or clearing requirements under the same Action version preserves the pin" do
    check all(ids <- uniq_list_of(integer(1..1_000_000), min_length: 1, max_length: 16)) do
      keys = Enum.map(ids, &"gateway.test.p#{&1}")
      permissions = Enum.map(keys, &permission/1)
      wire = snapshot(permissions, [action([])])

      assert {:ok, previous} = replace(wire)

      assert {:ok, current} =
               ProviderCatalog.replace(
                 previous,
                 %{wire | revision: 2, actions: [action(keys)]},
                 false
               )

      entry = current.entries[@read]
      assert entry.required_permissions == Enum.sort(keys)
      assert ProviderCatalog.contract(entry) == ProviderCatalog.contract(previous.entries[@read])

      assert {:ok, cleared} = ProviderCatalog.replace(current, %{wire | revision: 3}, false)
      assert cleared.entries[@read].required_permissions == []
      assert ProviderCatalog.contract(cleared.entries[@read]) == ProviderCatalog.contract(entry)
    end
  end

  defp replace(wire), do: ProviderCatalog.replace(%ProviderCatalog{}, wire, false)

  defp snapshot(permissions, actions),
    do: %GatewayActionCatalog{
      revision: 1,
      permissions: permissions,
      actions: actions,
      authoritative: true
    }

  defp permission(key) do
    %ExternalPermission{
      key: key,
      label: "Read",
      description: "Reads test data",
      category: "Testing",
      available: true
    }
  end

  defp action(requirements) do
    %ActionDescription{
      metadata: %ActionMetadata{
        key: @read,
        version: "1",
        name: "Read",
        description: "Reads test data"
      },
      input_schema_json: @schema,
      output_schema_json: @schema,
      required_permissions: requirements
    }
  end
end
