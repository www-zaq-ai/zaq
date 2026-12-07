defmodule Zaq.System.Actions.WritePublicConfig do
  @moduledoc "Replaces one allowlisted outbound HTTP setting through the authenticated Extension."

  use Jido.Action,
    name: "write_public_config",
    description: "Replace one writable global configuration value.",
    schema:
      Zoi.object(
        %{
          key: Zoi.string(),
          value:
            Zoi.union([
              Zoi.list(Zoi.string() |> Zoi.max(64)) |> Zoi.max(32),
              Zoi.boolean(),
              Zoi.string()
            ])
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(
        %{
          value: Zoi.union([Zoi.list(Zoi.string()), Zoi.boolean()]) |> Zoi.optional(),
          error:
            Zoi.enum([
              :unknown_config_key,
              :read_only,
              :invalid_configuration,
              :persistence_failed
            ])
            |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.System, as: Settings

  @writable_fields %{
    "custom_authorization_schemes" => {&Settings.replace_http_authorization_schemes/1, :list},
    "outbound_http_allowed_methods" => {&Settings.replace_http_allowed_methods/1, :list},
    "outbound_http_enabled" => {&Settings.replace_http_enabled/1, :boolean}
  }

  @impl Jido.Action
  def run(%{key: key, value: value}, %{extension: true, event_opts: event_opts}) do
    if event_opts[:confidential] == true do
      key
      |> replace(value)
      |> format_result()
    else
      {:error, :permission_denied}
    end
  end

  def run(_params, _context), do: {:error, :permission_denied}

  defp replace("user_portal_base_url", _value), do: {:error, :read_only}

  defp replace(key, value) do
    case Map.fetch(@writable_fields, key) do
      {:ok, {write, :list}} when is_list(value) -> write.(value)
      {:ok, {write, :boolean}} when is_boolean(value) -> write.(value)
      {:ok, _field} -> {:error, :invalid_configuration}
      :error -> {:error, :unknown_config_key}
    end
  end

  defp format_result({:ok, saved}), do: {:ok, %{value: saved}}

  defp format_result({:error, %Ecto.Changeset{}}), do: {:ok, %{error: :invalid_configuration}}

  defp format_result({:error, reason})
       when reason in [:read_only, :unknown_config_key, :invalid_configuration],
       do: {:ok, %{error: reason}}

  defp format_result({:error, _reason}), do: {:ok, %{error: :persistence_failed}}
end
