defmodule Zaq.ConnectorConfig.Settings do
  @moduledoc "Pure settings projections over connector maps, shared across service roles."

  @doc "Returns a stored nested settings map, or an empty map for malformed input."
  def nested(%{settings: settings}, key) when is_map(settings) do
    case Map.get(settings, key, %{}) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  def nested(_config, _key), do: %{}

  @doc "Applies submitted ingress options to adapter settings while preserving the paired identity."
  @spec merge_editable_settings(map(), map()) :: map()
  def merge_editable_settings(%{settings: saved}, edits) do
    for {namespace, %{"ingress" => ingress}} <- edits,
        is_map(ingress) and is_map(Map.get(saved, namespace, %{})),
        reduce: saved do
      acc -> put_in(acc, [Access.key(namespace, %{}), "ingress"], ingress)
    end
  end

  def jido_chat_settings(config), do: nested(config, "jido_chat")

  def jido_chat_setting(config, key, default \\ nil) when is_binary(key),
    do: Map.get(jido_chat_settings(config), key, default)

  @runtime_only_keys [:storage_namespaces, :storage_root, :sink_mfa]
  @excluded_ingress_keys @runtime_only_keys ++ Enum.map(@runtime_only_keys, &Atom.to_string/1)

  @doc "Returns effective ingress options, giving stored values precedence over provider defaults."
  @spec jido_chat_ingress(map()) :: map()
  def jido_chat_ingress(config) do
    defaults = jido_chat_defaults(config).ingress

    case jido_chat_setting(config, "ingress") do
      ingress when is_map(ingress) ->
        Map.merge(defaults, Map.drop(ingress, @excluded_ingress_keys))

      _ ->
        defaults
    end
  end

  def jido_chat_storage(config), do: jido_chat_defaults(config).storage

  defp jido_chat_defaults(%{provider: provider}) when provider in [:whatsapp, "whatsapp"] do
    %{
      ingress: %{"sync_history" => false, "sync_full_history" => false},
      storage: [storage_namespaces: [creds: :host]]
    }
  end

  defp jido_chat_defaults(_config), do: %{ingress: %{}, storage: []}

  def jido_chat_bot_name(config), do: jido_chat_setting(config, "bot_name")
  def jido_chat_bot_user_id(config), do: jido_chat_setting(config, "bot_user_id")
  def imap_settings(config), do: nested(config, "imap")

  def imap_selected_mailboxes(config) do
    config
    |> imap_settings()
    |> Map.get("selected_mailboxes", [])
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end
end
