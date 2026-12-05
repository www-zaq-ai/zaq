defmodule Zaq.System.Actions.CompareAndWriteEnrollmentState do
  @moduledoc "Conditionally advances the protected Gateway enrollment record."

  use Jido.Action,
    name: "compare_and_write_enrollment_state",
    description: "Write protected Gateway enrollment state only at the expected revision.",
    schema:
      Zoi.object(
        %{
          expected_revision: Zoi.union([Zoi.string(), Zoi.literal(nil)]),
          state: Zoi.string()
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(
        %{
          revision: Zoi.string() |> Zoi.optional(),
          error:
            Zoi.enum([:revision_conflict, :profile_inactive, :invalid_argument, :unavailable])
            |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System.EnrollmentState

  @impl Jido.Action
  def run(%{expected_revision: revision, state: state}, %{
        extension: true,
        enrollment_state_cas: true
      }) do
    case EnrollmentState.compare_and_write(revision, state) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:ok, %{error: reason}}
    end
  end

  def run(_, _), do: {:error, :permission_denied}
end
