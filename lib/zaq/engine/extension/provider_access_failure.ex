defmodule Zaq.Engine.Extension.ProviderAccessFailure do
  @moduledoc """
  Projects local, pre-dispatch Gateway authorization failures to safe Action errors.

  Jido wraps the Action error as `execution_error` and preserves its specific
  code and bounded permission details under `details`.
  """

  alias Zaq.Contracts.ExternalPermission

  @messages %{
    permission_denied:
      "You lack a required People permission. Ask an administrator to grant access.",
    action_not_authorized: "This caller is not authorized to run the Gateway Action.",
    permission_unavailable: "A required People permission is currently unavailable.",
    authorization_unavailable: "ZAQ could not verify access to the Gateway Action."
  }

  def failure(code, missing \\ []) when is_map_key(@messages, code),
    do: {:error, {:provider_access, code, missing}}

  def to_action_error({:provider_access, code, missing}) when is_map_key(@messages, code) do
    error = %{type: code, message: Map.fetch!(@messages, code), retryable?: false, retry: false}

    if code == :permission_denied and valid_missing?(missing) do
      Map.put(error, :missing_permissions, Enum.map(missing, &Map.take(&1, [:key, :label])))
    else
      error
    end
  end

  @doc "Returns a cancellation code without retaining permission details in the job."
  def cancellation({:error, %Jido.Action.Error.ExecutionFailureError{details: details}}),
    do: cancellation({:error, details})

  def cancellation({:error, %{type: code, retry: false}}) when is_map_key(@messages, code),
    do: {:cancel, {:error, code}}

  def cancellation(result), do: result

  defp valid_missing?([_ | _] = missing) when length(missing) <= 16 do
    Enum.all?(missing, &valid_permission?/1) and
      Enum.uniq_by(missing, & &1.key) == missing
  end

  defp valid_missing?(_), do: false

  defp valid_permission?(%{key: key, label: label}),
    do: ExternalPermission.key?(key) and ExternalPermission.text?(:label, label)

  defp valid_permission?(_), do: false
end
