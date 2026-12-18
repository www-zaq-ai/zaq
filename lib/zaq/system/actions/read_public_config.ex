defmodule Zaq.System.Actions.ReadPublicConfig do
  @moduledoc "Reads explicitly public boot configuration and effective outbound HTTP policy values."

  use Jido.Action,
    name: "read_public_config",
    description: "Read a public ZAQ configuration value.",
    schema: Zoi.object(%{key: Zoi.string()}, unrecognized_keys: :error),
    output_schema:
      Zoi.object(
        %{
          value:
            Zoi.union([Zoi.string(), Zoi.list(Zoi.string()), Zoi.boolean()]) |> Zoi.optional(),
          error: Zoi.enum([:unknown_config_key, :configuration_unavailable]) |> Zoi.optional()
        },
        unrecognized_keys: :error
      )

  alias Zaq.Config
  alias Zaq.System, as: Settings

  @readable_policy_fields %{
    "custom_authorization_schemes" => :custom_authorization_schemes,
    "outbound_http_allowed_methods" => :allowed_methods,
    "outbound_http_enabled" => :enabled
  }

  @impl Jido.Action
  def run(%{key: "user_portal_base_url"}, _context) do
    case Config.get(:zaq, :user_portal_base_url, nil) do
      url when is_binary(url) -> {:ok, %{value: url}}
      _ -> {:ok, %{error: :configuration_unavailable}}
    end
  end

  def run(%{key: key}, _context) do
    case Map.fetch(@readable_policy_fields, key) do
      {:ok, field} -> {:ok, %{value: Map.fetch!(Settings.get_outbound_http_policy(), field)}}
      :error -> {:ok, %{error: :unknown_config_key}}
    end
  end
end
