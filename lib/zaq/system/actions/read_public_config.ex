defmodule Zaq.System.Actions.ReadPublicConfig do
  @moduledoc "Reads explicitly allowlisted effective application configuration."

  use Jido.Action,
    name: "read_public_config",
    description: "Read a public ZAQ configuration value.",
    schema: Zoi.object(%{key: Zoi.string()}, unrecognized_keys: :error),
    output_schema: Zoi.object(%{value: Zoi.string()}, unrecognized_keys: :error)

  alias Zaq.Config

  @public_keys %{"user_portal_base_url" => :user_portal_base_url}

  @impl Jido.Action
  def run(%{key: key}, _context) do
    with {:ok, config_key} <- Map.fetch(@public_keys, key),
         url = Config.get(:zaq, config_key, nil),
         true <- portal_url?(url) do
      {:ok, %{value: url}}
    else
      :error -> {:error, :unknown_config_key}
      false -> {:error, :invalid_portal_url}
    end
  end

  defp portal_url?(url) when is_binary(url) and byte_size(url) <= 8_192 do
    case URI.new(url) do
      {:ok, %URI{host: host, port: port, userinfo: nil, query: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        valid_origin?(uri)

      _ ->
        false
    end
  end

  defp portal_url?(_url), do: false

  defp valid_origin?(%URI{scheme: "https", host: host}) do
    valid_dns_name?(host) or
      match?({:ok, _}, :inet.parse_address(String.to_charlist(host)))
  end

  defp valid_origin?(%URI{scheme: "http", host: host}) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> String.downcase(host) == "localhost"
    end
  end

  defp valid_origin?(_uri), do: false

  defp valid_dns_name?(host) do
    byte_size(host) <= 253 and
      host
      |> String.replace_suffix(".", "")
      |> String.split(".")
      |> Enum.all?(&Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/i, &1))
  end
end
