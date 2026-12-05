defmodule Zaq.System.Actions.ReadSetting do
  @moduledoc "Reads a persisted setting with an optional key prefix from trusted context."

  use Jido.Action,
    name: "read_setting",
    description: "Read a stored setting, optionally decrypting its value.",
    schema:
      Zoi.object(
        %{
          key: Zoi.string() |> Zoi.regex(~r/^[a-z0-9][a-z0-9_.-]{0,127}(?![\s\S])/),
          decrypt: Zoi.boolean()
        },
        unrecognized_keys: :error
      ),
    output_schema:
      Zoi.object(
        %{found: Zoi.boolean(), value: Zoi.string() |> Zoi.optional()},
        unrecognized_keys: :error
      )

  alias Zaq.System, as: Settings
  alias Zaq.System.{EnrollmentState, SecretConfig}

  @impl Jido.Action
  def run(%{key: key, decrypt: decrypt}, %{settings_prefix: prefix}) when is_binary(prefix) do
    key = prefix <> key

    EnrollmentState.with_legacy_access(key, fn ->
      case Settings.get_config(key, log: false, telemetry_event: nil) do
        nil -> {:ok, %{found: false}}
        value -> setting_result(value, decrypt)
      end
    end)
  end

  def run(params, context) when is_map(context) and not is_map_key(context, :settings_prefix) do
    run(params, %{settings_prefix: ""})
  end

  def run(_params, _context), do: {:error, :permission_denied}

  defp setting_result(value, false), do: {:ok, %{found: true, value: value}}

  defp setting_result(value, true) do
    with {:ok, plaintext} <- SecretConfig.decrypt_strict(value) do
      {:ok, %{found: true, value: plaintext}}
    end
  end
end
