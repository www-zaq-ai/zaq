defmodule Zaq.System.Actions.ReadPublicConfig do
  @moduledoc "Reads allowlisted application configuration as stored."

  use Jido.Action,
    name: "read_public_config",
    description: "Read a public ZAQ configuration value.",
    schema: Zoi.object(%{key: Zoi.string()}, unrecognized_keys: :error),
    output_schema:
      Zoi.object(
        %{value: Zoi.union([Zoi.string(), Zoi.list(Zoi.string())])},
        unrecognized_keys: :error
      )

  alias Zaq.Config
  alias Zaq.System, as: Settings

  @public_keys %{"user_portal_base_url" => :user_portal_base_url}

  @impl Jido.Action
  def run(%{key: "custom_authorization_schemes"}, _context) do
    {:ok, %{value: Settings.get_outbound_http_policy().custom_authorization_schemes}}
  end

  def run(%{key: key}, _context) do
    case Map.fetch(@public_keys, key) do
      {:ok, config_key} -> {:ok, %{value: Config.get(:zaq, config_key, nil)}}
      :error -> {:error, :unknown_config_key}
    end
  end
end
