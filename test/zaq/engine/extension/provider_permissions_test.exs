defmodule Zaq.Engine.Extension.ProviderPermissionsTest do
  use Zaq.DataCase, async: true, group: :people_permission_grants

  alias Zaq.Accounts.{People, PeoplePermissions}
  alias Zaq.Engine.Extension.{ProviderCatalog, ProviderContracts, ProviderPermissions}

  @key "gateway.test.read"

  test "a source authorization revoked during the People check suppresses missing grant details" do
    definition = %{
      key: @key,
      label: "Read database",
      description: "Test permission",
      category: "Testing",
      display_order: 0,
      available: true
    }

    definitions = %{@key => definition}
    publication = ProviderContracts.publication_generation()

    assert :ok =
             ProviderContracts.publish(
               %ProviderCatalog{authoritative?: true, permissions: definitions},
               publication
             )

    {:ok, person} = People.create_person(%{full_name: "Database reader"})
    assert {:missing, [@key]} = PeoplePermissions.external_access(person, [@key])
    {:ok, authorization} = Agent.start_link(fn -> :ok end)

    target = %{
      permission_actor: {%{person: %{id: person.id}}, false},
      authorize: fn ->
        Agent.get_and_update(authorization, &{&1, {:error, :action_not_authorized}})
      end
    }

    assert {:error, :action_not_authorized} =
             ProviderPermissions.check(target, [@key], definitions, publication)
  end

  test "a database verification failure has no missing permissions" do
    parent = self()

    spawn(fn ->
      result = ProviderPermissions.check(%{authorize: fn -> :ok end}, [@key], %{}, 1)
      send(parent, {:verification_result, result})
    end)

    assert_receive {:verification_result,
                    {:error, {:provider_access, :authorization_unavailable, []}}}
  end
end
