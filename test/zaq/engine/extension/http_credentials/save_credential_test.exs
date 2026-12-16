defmodule Zaq.Engine.Extension.HttpCredentials.SaveCredentialTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.HttpCredentials.SaveCredential

  @create_args %{
    provider_id: "550e8400-e29b-41d4-a716-446655440000",
    name: "Fixture HTTP credential",
    token: "fixture-token"
  }

  test "rejects a context without the Extension marker" do
    assert {:error, :permission_denied} =
             SaveCredential.run(@create_args, %{event_opts: [confidential: true]})
  end

  property "only the exact Extension marker is authorized" do
    check all(
            marker <- one_of([member_of([false, nil, "true"]), integer(0..10)]),
            max_runs: 20
          ) do
      assert {:error, :permission_denied} =
               SaveCredential.run(@create_args, %{
                 extension: marker,
                 event_opts: [confidential: true]
               })
    end
  end
end
