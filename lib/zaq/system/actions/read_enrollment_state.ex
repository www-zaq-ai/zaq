defmodule Zaq.System.Actions.ReadEnrollmentState do
  @moduledoc "Reads the protected enrollment record for a negotiated Extension peer."

  use Jido.Action,
    name: "read_enrollment_state",
    description: "Read the protected Gateway enrollment state and its revision.",
    schema: Zoi.object(%{}, unrecognized_keys: :error),
    output_schema:
      Zoi.object(
        %{
          found: Zoi.boolean() |> Zoi.optional(),
          revision: Zoi.string() |> Zoi.optional(),
          state: Zoi.string() |> Zoi.optional(),
          error: Zoi.enum([:profile_inactive, :unavailable]) |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System.EnrollmentState

  @impl Jido.Action
  def run(%{}, %{extension: true, enrollment_state_cas: true}) do
    case EnrollmentState.read() do
      {:ok, snapshot} -> {:ok, snapshot}
      {:error, reason} -> {:ok, %{error: reason}}
    end
  end

  def run(_, _), do: {:error, :permission_denied}
end
