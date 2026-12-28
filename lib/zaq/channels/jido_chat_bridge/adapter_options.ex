defmodule Zaq.Channels.JidoChatBridge.AdapterOptions do
  @moduledoc """
  Builds the credential options `Zaq.Channels.JidoChatBridge` passes to jido_chat
  adapters, so per-provider credential shapes live in one place.

  Mattermost, Discord and Telegram use the default `[url: url, token: token]`.
  """

  alias Jido.Chat.Adapter
  alias Zaq.Channels.{Bridge, JidoChatBridge}
  alias Zaq.ConnectorConfig.Settings

  def runtime_options(config, runtime_opts) do
    context = Map.merge(config, Map.new(Keyword.take(runtime_opts, [:device_binding])))
    [sink_mfa: {JidoChatBridge, :from_listener, [context]}] ++ storage(config, runtime_opts)
  end

  def delivery(provider, adapter, connection) do
    if Bridge.linked_device?(provider) do
      case connection do
        %{id: id} when is_integer(id) ->
          opts = runtime_options(%{id: id, provider: provider}, [])
          Adapter.connection_options(adapter, nil, opts)

        _ ->
          {:error, :missing_connection_details}
      end
    else
      {:ok, build(provider, connection)}
    end
  end

  @doc "Merges trusted storage overrides with the provider defaults."
  def storage(config, runtime_opts) do
    config
    |> Settings.jido_chat_storage()
    |> Keyword.merge(Keyword.take(runtime_opts, [:storage_namespaces, :storage_root]))
  end

  @doc "Returns the adapter credential options for `provider` from a connection map or config."
  @spec build(atom() | String.t() | nil, map()) :: keyword()
  def build(_provider, connection) when is_map(connection) do
    [url: value(connection, :url), token: value(connection, :token)]
  end

  defp value(connection, key),
    do: Map.get(connection, key) || Map.get(connection, Atom.to_string(key))
end
