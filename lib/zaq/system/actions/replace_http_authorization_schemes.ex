defmodule Zaq.System.Actions.ReplaceHttpAuthorizationSchemes do
  @moduledoc "Replaces the global outbound HTTP custom Authorization scheme allowlist."

  use Jido.Action,
    name: "replace_http_authorization_schemes",
    description: "Replace only the global custom Authorization scheme allowlist.",
    schema:
      Zoi.object(
        %{schemes: Zoi.list(Zoi.string() |> Zoi.max(64)) |> Zoi.max(32)},
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(
        %{
          schemes: Zoi.list(Zoi.string()) |> Zoi.optional(),
          error: Zoi.enum([:invalid_configuration, :persistence_failed]) |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System, as: Settings

  @impl Jido.Action
  def run(%{schemes: schemes}, %{extension: true}) do
    case Settings.replace_http_authorization_schemes(schemes) do
      {:ok, saved} -> {:ok, %{schemes: saved}}
      {:error, %Ecto.Changeset{}} -> {:ok, %{error: :invalid_configuration}}
      {:error, _} -> {:ok, %{error: :persistence_failed}}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
