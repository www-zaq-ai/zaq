defmodule Zaq.Engine.Extension.ProviderContractsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Engine.Extension.{ProviderCatalog, ProviderContracts}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionMetadata,
    GatewayActionCatalog
  }

  @key "gateway.inventory.item.list"
  @empty ~s({"type":"object","properties":{},"required":[],"additionalProperties":false})
  @changed ~s({"type":"object","properties":{"limit":{"type":"integer"}},"required":[],"additionalProperties":false})

  test "the ledger accepts only the singleton row" do
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Zaq.Repo.query(
               "INSERT INTO extension_provider_contracts (id) VALUES (2)",
               [],
               mode: :savepoint
             )

    assert :ok = ProviderContracts.pin(catalog(declaration(@key, "1", @empty)))
  end

  test "retains an exact contract after withdrawal and a fresh directory" do
    initial = declaration(@key, "1", @empty)
    edited = declaration(@key, "1", @changed)

    assert :ok = ProviderContracts.pin(catalog(initial))
    assert :ok = ProviderContracts.pin(%ProviderCatalog{})
    assert {:error, :invalid_envelope} = ProviderContracts.pin(catalog(edited))
    assert :ok = ProviderContracts.pin(catalog(initial))
    assert :ok = ProviderContracts.pin(catalog(declaration(@key, "2", @changed)))
    assert {:error, :invalid_envelope} = ProviderContracts.pin(catalog(edited))
  end

  test "a rejected replacement does not retain any of its new contracts" do
    other_key = "gateway.inventory.other.list"

    assert :ok = ProviderContracts.pin(catalog(declaration(@key, "1", @empty)))

    replacement =
      catalog([declaration(@key, "1", @changed), declaration(other_key, "1", @empty)])

    assert {:error, :invalid_envelope} = ProviderContracts.pin(replacement)
    assert :ok = ProviderContracts.pin(catalog(declaration(other_key, "1", @changed)))
  end

  test "presentation-only schema changes do not change the pinned contract" do
    described =
      ~s({"description":"List items","additionalProperties":false,"required":[],"properties":{},"type":"object"})

    assert :ok = ProviderContracts.pin(catalog(declaration(@key, "1", @empty)))
    assert :ok = ProviderContracts.pin(catalog(declaration(@key, "1", described)))
  end

  defp catalog(actions) do
    {:ok, catalog} =
      ProviderCatalog.replace(
        %ProviderCatalog{},
        %GatewayActionCatalog{revision: 1, actions: List.wrap(actions)},
        false
      )

    catalog
  end

  defp declaration(key, version, input) do
    %ActionDescription{
      metadata: %ActionMetadata{
        key: key,
        version: version,
        name: "List",
        description: "Lists items"
      },
      input_schema_json: input,
      output_schema_json: @empty
    }
  end
end
