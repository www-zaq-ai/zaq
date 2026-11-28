defmodule Zaq.Engine.Extension.Client do
  @moduledoc """
  Opens the local Extension gateway stream over mutually authenticated TLS/UDS.
  The unary Health helper remains for compatibility checks, not runtime monitoring.
  Transport failures are reduced to safe reason codes; health does not confer entitlement.
  """

  alias GRPC.Client.Connection
  alias Zaq.Engine.Extension.ConnectCodec
  alias Zaq.Engine.Extension.Credentials
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{Gateway, HealthRequest, HealthResponse}

  @doc "Returns validated node-local connection settings, or an optional/configuration error."
  @spec settings(keyword()) :: {:ok, keyword()} | {:error, atom()}
  def settings(opts \\ []) do
    settings =
      Keyword.get_lazy(opts, :settings, fn -> Zaq.Config.get(:zaq, __MODULE__, [], opts) end)

    case settings do
      [] ->
        {:error, :unconfigured}

      [shared_root: root] when is_binary(root) ->
        if Path.type(root) == :absolute and not String.contains?(root, <<0>>) do
          {:ok, settings}
        else
          {:error, :invalid_configuration}
        end

      _ ->
        {:error, :invalid_configuration}
    end
  end

  @doc "Performs one bounded Health call and releases its connection."
  @spec health(keyword()) :: {:ok, :healthy} | {:error, atom()}
  def health(opts \\ []) do
    with {:ok, credentials} <- credentials(opts) do
      probe(credentials, Keyword.get(opts, :connection_name, make_ref()))
    end
  rescue
    _ -> {:error, :invalid_configuration}
  catch
    :exit, _ -> {:error, :unreachable}
  end

  @doc """
  Opens a bidirectional RPC without closing its request side.
  Requires `:connection_name` so the owner can release the connection, including failed setup.
  """
  @spec connect(keyword()) :: {:ok, struct()} | {:error, atom()}
  def connect(opts \\ []) do
    with {:ok, credentials} <- credentials(opts),
         :ok <- expected_generation(credentials, Keyword.get(opts, :replacement)),
         {:ok, channel, _alert_seen} <-
           open_connection(credentials, Keyword.fetch!(opts, :connection_name)) do
      {:ok, Gateway.Stub.connect(channel, timeout: :infinity, codec: ConnectCodec)}
    end
  rescue
    _ -> {:error, :rpc_error}
  catch
    :exit, _ -> {:error, :unreachable}
  end

  @doc "Releases the named connection, including after its reader is stopped."
  @spec disconnect(reference()) :: :ok
  def disconnect(name) do
    Connection.disconnect(name)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp credentials(opts) do
    with {:ok, [shared_root: root]} <- settings(opts), do: Credentials.load(root)
  end

  defp expected_generation(_credentials, nil), do: :ok

  defp expected_generation(%{generation: generation}, %{credential_generation: generation}),
    do: :ok

  defp expected_generation(_credentials, _replacement), do: {:error, :unreachable}

  defp probe(settings, name) do
    case open_connection(settings, name) do
      {:ok, channel, alert_seen} ->
        try do
          case Gateway.Stub.health(channel, %HealthRequest{}, timeout: 2_000) do
            {:ok, %HealthResponse{status: "ok"}} -> {:ok, :healthy}
            {:ok, %HealthResponse{}} -> {:error, :unexpected_status}
            {:error, _} -> {:error, late_tls_error(alert_seen, :rpc_error)}
          end
        after
          disconnect(name)
        end

      {:error, _} = error ->
        error
    end
  end

  defp open_connection(settings, name) do
    # A bare socket path takes gRPC's legacy insecure branch even with credentials.
    target = "unix://" <> settings[:socket_path]
    alert_seen = :atomics.new(1, [])

    case GRPC.Stub.connect(target,
           name: name,
           adapter: GRPC.Client.Adapters.Gun,
           cred: credential(settings),
           connect_timeout: 1_500,
           adapter_opts: [
             event_handler: {Zaq.Engine.Extension.TLSEvents, alert_seen},
             retry: 0,
             connect_timeout: 1_000,
             tls_handshake_timeout: 1_000,
             await_timeout: 1_200,
             response_window: 65_536,
             http2_opts: %{closing_timeout: 100}
           ]
         ) do
      {:ok, channel} ->
        {:ok, channel, alert_seen}

      {:error, reason} ->
        {:error, late_tls_error(alert_seen, connection_error(reason))}
    end
  end

  defp late_tls_error(alert_seen, fallback) do
    if :atomics.get(alert_seen, 1) == 1, do: :tls_error, else: fallback
  end

  defp credential(settings) do
    GRPC.Credential.new(
      ssl: [
        cacerts: settings.cacerts,
        cert: settings.cert,
        key: settings.key,
        verify: :verify_peer,
        versions: [:"tlsv1.3"],
        session_tickets: :disabled,
        server_name_indication: String.to_charlist(settings[:server_name]),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
        alpn_advertised_protocols: ["h2"]
      ]
    )
  end

  defp connection_error({:tls_alert, _}), do: :tls_error
  defp connection_error(:alpn_required), do: :tls_error
  defp connection_error({:options, _}), do: :invalid_configuration

  defp connection_error(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> connection_error()

  defp connection_error(reasons) when is_list(reasons) do
    Enum.find_value(reasons, :unreachable, fn reason ->
      case connection_error(reason) do
        :unreachable -> nil
        error -> error
      end
    end)
  end

  defp connection_error(_reason), do: :unreachable
end
