defmodule Zaq.Engine.Extension.ProviderAccessFailureTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Jido.AI.{Error, Turn}
  alias Zaq.Engine.Extension.ProviderAccessFailure

  property "only bounded, unique keys and labels survive Jido error wrapping" do
    check all(numbers <- uniq_list_of(integer(1..100), min_length: 1, max_length: 16)) do
      permissions =
        Enum.map(numbers, &%{key: "gateway.test.p#{&1}", label: "Accès #{&1}", hidden: "private"})

      failure =
        ProviderAccessFailure.to_action_error({:provider_access, :permission_denied, permissions})

      wrapped = Jido.Action.Error.execution_error(failure.message, Map.delete(failure, :message))
      refute Jido.Action.Error.retryable?(wrapped)

      assert ProviderAccessFailure.cancellation({:error, wrapped}) ==
               {:cancel, {:error, :permission_denied}}

      envelope =
        wrapped |> Error.normalize() |> then(&Turn.format_tool_result_content({:error, &1}))

      assert %{"ok" => false, "error" => error} = Jason.decode!(envelope)
      assert error["type"] == "execution_error"
      assert error["details"]["type"] == "permission_denied"
      assert error["retryable?"] == false
      assert error["message"] =~ "administrator"

      assert error["details"]["missing_permissions"] ==
               Enum.map(permissions, &%{"key" => &1.key, "label" => &1.label})
    end
  end

  test "malformed details never leak and only a grant denial carries permission names" do
    permission = %{key: "gateway.database.register", label: "Register"}

    for code <- [:action_not_authorized, :permission_unavailable, :authorization_unavailable] do
      error = ProviderAccessFailure.to_action_error({:provider_access, code, [permission]})
      assert %{type: ^code, retryable?: false, retry: false} = error
      refute Map.has_key?(error, :missing_permissions)
    end

    for missing <- [
          [],
          [permission | :invalid_tail],
          [permission, permission],
          [%{permission | label: <<255>>}],
          [%{permission | label: String.duplicate("a", 129)}],
          Enum.map(1..17, &%{permission | key: "gateway.test.p#{&1}"})
        ] do
      error =
        ProviderAccessFailure.to_action_error({:provider_access, :permission_denied, missing})

      assert error.type == :permission_denied
      refute Map.has_key?(error, :missing_permissions)
    end
  end
end
