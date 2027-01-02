defmodule Zaq.Engine.Extension.ProviderFailure do
  @moduledoc """
  Confidential failure detail for the authorized caller of a Gateway Action.
  Consumers without diagnostic access receive only the failure code or uncertainty.
  """

  alias Zaq.Engine.Extension.ProviderSchema

  @derive {Inspect, only: [:code, :effects_may_have_occurred]}
  @enforce_keys [:code, :effects_may_have_occurred, :safe_message]
  defstruct @enforce_keys ++ [argument_issues: [], disclosure: nil]

  @max_issues 32

  def from_wire(failure, call) do
    %__MODULE__{
      code: failure.code,
      effects_may_have_occurred: failure.effects_may_have_occurred,
      safe_message: failure.safe_message,
      argument_issues: issues(failure, call)
    }
  end

  def structured?(
        %{code: :INVALID_ARGUMENT, effects_may_have_occurred: false, argument_issues: [_ | _]},
        %{relay?: false}
      ),
      do: true

  def structured?(_failure, _call), do: false

  defp issues(failure, call) do
    issues = failure.argument_issues
    if structured?(failure, call) and valid_issues?(issues, call.properties), do: issues, else: []
  end

  defp valid_issues?(issues, properties) do
    count = Enum.count_until(issues, @max_issues + 1)

    count <= @max_issues and MapSet.size(MapSet.new(issues, & &1.argument)) == count and
      Enum.all?(issues, fn issue ->
        Map.has_key?(properties, issue.argument) and ProviderSchema.text?(issue.message, 256) and
          not String.contains?(issue.message, ["<", ">"])
      end)
  end

  def reason(%__MODULE__{effects_may_have_occurred: true}), do: :outcome_unknown
  def reason(%__MODULE__{code: code}), do: code
end
