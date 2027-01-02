defmodule Zaq.Engine.Extension.ProviderContractsTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts.PeoplePermissions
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

  test "a replacement publisher retains grants and fences a late destructive snapshot" do
    old = ProviderContracts.publication_generation()
    current = ProviderContracts.publication_generation()
    key = "gateway.inventory.read"
    initial = permission_catalog(key)

    assert :ok = ProviderContracts.publish(initial, old)
    assert {:ok, grant} = PeoplePermissions.grant_external(:everyone, key)
    assert :ok = ProviderContracts.publish(initial, current)
    assert PeoplePermissions.list_external_grants() == [grant]

    retired = %{initial | permissions: %{}}
    assert {:error, :invalid_envelope} = ProviderContracts.publish(retired, old)
    assert PeoplePermissions.list_external_grants() == [grant]

    assert :ok = ProviderContracts.publish(retired, current)
    assert :ok = ProviderContracts.publish(initial, current)
    assert PeoplePermissions.list_external_grants() == []
    assert [%{id: id}] = PeoplePermissions.list_external_definitions()
    refute id == grant.permission_id
  end

  test "reconciliation rolls back pins and publisher fencing on invalid persistence" do
    old = ProviderContracts.publication_generation()
    candidate = ProviderContracts.publication_generation()
    key = "gateway.inventory.read"
    initial = permission_catalog(key)
    assert :ok = ProviderContracts.publish(initial, old)

    invalid = %{initial | permissions: %{key => %{initial.permissions[key] | category: ""}}}
    assert {:error, :invalid_envelope} = ProviderContracts.publish(invalid, candidate)
    assert :ok = ProviderContracts.publish(initial, old)
    assert [%{key: ^key, category: "Inventory"}] = PeoplePermissions.list_external_definitions()
  end

  defp permission_catalog(key) do
    definition = %{
      key: key,
      label: "Read inventory",
      description: "Lists items",
      category: "Inventory",
      display_order: 10,
      available: true
    }

    %ProviderCatalog{revision: 1, authoritative?: true, permissions: %{key => definition}}
  end

  defp catalog(actions) do
    {:ok, catalog} =
      ProviderCatalog.replace(
        %ProviderCatalog{},
        %GatewayActionCatalog{revision: 1, actions: List.wrap(actions), authoritative: true},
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
