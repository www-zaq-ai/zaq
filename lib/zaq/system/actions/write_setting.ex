defmodule Zaq.System.Actions.WriteSetting do
  @moduledoc "Writes a persisted setting with an optional key prefix from trusted context."

  use Jido.Action,
    name: "write_setting",
    description: "Upsert a stored setting in clear or encrypted form.",
    schema:
      Zoi.object(
        %{
          key: Zoi.string() |> Zoi.regex(~r/^[a-z0-9][a-z0-9_.-]{0,127}(?![\s\S])/),
          value: Zoi.string(),
          encrypted: Zoi.boolean()
        },
        unrecognized_keys: :error
      ),
    output_schema: Zoi.object(%{}, unrecognized_keys: :error)

  alias Zaq.System, as: Settings
  alias Zaq.System.{EnrollmentState, SecretConfig}

  @impl Jido.Action
  def run(%{key: key, value: value, encrypted: encrypted}, %{settings_prefix: prefix})
      when is_binary(prefix) do
    key = prefix <> key
    EnrollmentState.with_legacy_access(key, fn -> write(key, value, encrypted) end)
  end

  def run(params, context) when is_map(context) and not is_map_key(context, :settings_prefix) do
    run(params, %{settings_prefix: ""})
  end

  def run(_params, _context), do: {:error, :permission_denied}

  defp write(key, value, encrypted) do
    with {:ok, stored} <- stored_value(value, encrypted),
         {:ok, _} <-
           Settings.set_config(key, stored,
             empty_values: [],
             log: false,
             telemetry_event: nil
           ) do
      {:ok, %{}}
    else
      {:error, %Ecto.Changeset{}} -> {:error, :persistence_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stored_value(value, true), do: SecretConfig.encrypt(value)

  defp stored_value(value, false) do
    if :binary.match(value, <<0>>) == :nomatch, do: {:ok, value}, else: {:error, :invalid_value}
  end
end
