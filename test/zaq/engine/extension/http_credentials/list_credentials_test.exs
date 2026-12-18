defmodule Zaq.Engine.Extension.HttpCredentials.ListCredentialsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.HttpCredentials.ListCredentials
  alias Zaq.System, as: Settings

  test "returns not_found when the provider does not exist" do
    provider_id = 2_147_483_647
    assert Settings.get_http_credential_provider(provider_id) == nil

    assert ListCredentials.run(%{provider_id: provider_id}, %{extension: true}) ==
             {:ok, %{error: :not_found}}
  end

  test "denies a caller without Extension context" do
    assert ListCredentials.run(%{provider_id: 1}, %{}) == {:error, :permission_denied}
  end

  property "requires the literal true Extension context regardless of valid list arguments" do
    positive_id = integer(1..2_147_483_647)
    filters = StreamData.optional_map(%{id: positive_id, after_id: positive_id})

    check all(
            provider_id <- positive_id,
            filters <- filters,
            context <-
              StreamData.one_of([
                StreamData.constant(%{}),
                StreamData.constant(%{extension: false}),
                StreamData.constant(%{extension: "true"})
              ]),
            max_runs: 30
          ) do
      params = Map.put(filters, :provider_id, provider_id)
      assert ListCredentials.run(params, context) == {:error, :permission_denied}
    end
  end
end
