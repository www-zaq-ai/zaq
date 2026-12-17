defmodule Zaq.Engine.Extension.HttpCredentials.DeleteCredentialTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Extension.HttpCredentials.{DeleteCredential, SaveCredential, SaveProvider}
  alias Zaq.System

  setup do
    assert {:ok, ["GatewayEnrollment"]} =
             System.replace_http_authorization_schemes(["GatewayEnrollment"])

    context = %{extension: true, event_opts: [confidential: true]}

    assert {:ok, %{id: provider_id}} =
             ActionContract.execute(
               SaveProvider,
               %{
                 name: "Deletion test provider",
                 authorization_scheme: "GatewayEnrollment",
                 host_patterns: ["portal.example.com"],
                 enabled: true
               },
               context
             )

    assert {:ok, %{id: credential_id}} =
             ActionContract.execute(
               SaveCredential,
               %{
                 name: "Deletion test credential",
                 provider_id: provider_id,
                 token: "fixture-token"
               },
               context
             )

    %{context: context, credential_id: credential_id, provider_id: provider_id}
  end

  test "an unavailable provider cannot delete a credential, while its matching provider can",
       %{context: context, credential_id: id, provider_id: provider_id} do
    unavailable_provider_id = 9_223_372_036_854_775_807
    assert System.get_http_credential_provider(unavailable_provider_id) == nil

    assert {:ok, %{error: :not_found}} =
             ActionContract.execute(
               DeleteCredential,
               %{id: id, provider_id: unavailable_provider_id},
               context
             )

    assert {:ok, %{id: ^id}} = Connect.fetch_credential(id, access_scopes: ["extension"])

    assert {:ok, %{deleted: true}} =
             ActionContract.execute(
               DeleteCredential,
               %{id: id, provider_id: provider_id},
               context
             )

    assert Connect.fetch_credential(id, access_scopes: ["extension"]) == {:error, :not_found}
  end

  property "a missing or non-true Extension marker cannot delete a credential",
           %{credential_id: id, provider_id: provider_id} do
    params = %{id: id, provider_id: provider_id}

    assert DeleteCredential.run(params, %{}) == {:error, :permission_denied}

    assert {:ok, %{id: ^id}} = Connect.fetch_credential(id, access_scopes: ["extension"])

    check all(marker <- StreamData.member_of([false, nil, "true", 1]), max_runs: 12) do
      assert DeleteCredential.run(params, %{
               extension: marker,
               event_opts: [confidential: true]
             }) == {:error, :permission_denied}

      assert {:ok, %{id: ^id}} = Connect.fetch_credential(id, access_scopes: ["extension"])
    end
  end
end
