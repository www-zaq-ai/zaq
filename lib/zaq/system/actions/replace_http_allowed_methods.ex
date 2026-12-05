defmodule Zaq.System.Actions.ReplaceHttpAllowedMethods do
  @moduledoc "Replaces the outbound HTTP method allowlist through the Extension."

  use Jido.Action,
    name: "replace_http_allowed_methods",
    description: "Replace only the global outbound HTTP method allowlist.",
    schema:
      Zoi.object(
        %{methods: Zoi.list(Zoi.string() |> Zoi.max(16)) |> Zoi.max(32)},
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(
        %{
          methods: Zoi.list(Zoi.string()) |> Zoi.optional(),
          error: Zoi.enum([:invalid_configuration, :persistence_failed]) |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System, as: Settings

  @impl Jido.Action
  def run(%{methods: methods}, %{extension: true}) do
    case Settings.replace_http_allowed_methods(methods) do
      {:ok, saved} -> {:ok, %{methods: saved}}
      {:error, %Ecto.Changeset{}} -> {:ok, %{error: :invalid_configuration}}
      {:error, _} -> {:ok, %{error: :persistence_failed}}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}
end
