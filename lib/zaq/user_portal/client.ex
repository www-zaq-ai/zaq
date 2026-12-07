defmodule Zaq.UserPortal.Client do
  @moduledoc """
  HTTP client for the Zaq User Portal API.

  Handles user provisioning via POST /onboarding, which creates the user
  in LiteLLM and returns their API key.

  ## Testing

  Application code calls the portal through the configurable client returned by
  `Application.get_env(:zaq, :user_portal_client, __MODULE__)`, so tests mock
  `Zaq.UserPortal.ClientMock` (a `Mox` mock of `Zaq.UserPortal.ClientBehaviour`).

  This module — the real HTTP client — is exercised directly only by its own unit
  test, which configures `Req.Test` plumbing in its setup.
  """

  @behaviour Zaq.UserPortal.ClientBehaviour

  alias Zaq.System.MachineSignals

  require Logger

  @doc """
  Fetches onboarding metadata for the given slug.

  Returns `{:ok, metadata}` on success. Any failure — connection refused,
  timeout, non-200, or unexpected body — returns `:unavailable`.
  """
  @impl Zaq.UserPortal.ClientBehaviour
  def fetch_onboarding(slug), do: fetch_onboarding_metadata(slug)

  @impl Zaq.UserPortal.ClientBehaviour
  def onboard_user(email) when is_binary(email) do
    base_url = Application.fetch_env!(:zaq, :user_portal_base_url)

    req_opts =
      [
        url: base_url <> "/onboarding",
        json: Map.merge(installation_signals(), %{email: email, plan: "free"}),
        retry: false
      ]
      |> Keyword.merge(req_options())

    case Req.post(req_opts) do
      {:ok, %{status: 200, body: %{"user" => %{"litellm_api_key" => key}}}}
      when is_binary(key) ->
        {:ok, %{litellm_api_key: key}}

      {:ok, %{status: status, body: body}} ->
        Logger.warning("User portal onboarding returned #{status}: #{inspect(body)}")
        {:error, {status, body}}

      {:error, reason} ->
        Logger.warning("User portal onboarding HTTP error: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl Zaq.UserPortal.ClientBehaviour
  def connect(portal_token, request_bind_token? \\ false)
      when is_binary(portal_token) and is_boolean(request_bind_token?) do
    payload = installation_signals()

    payload =
      if request_bind_token?, do: Map.put(payload, :request_bind_token, true), else: payload

    case post_setup("/connect", payload, bearer(portal_token)) do
      {:ok, %{status: 200, body: body}} -> parse_connection(body, request_bind_token?)
      {:ok, %{status: status}} -> {:error, {:portal_status, status}}
      {:error, _reason} -> {:error, :portal_unavailable}
    end
  end

  @impl Zaq.UserPortal.ClientBehaviour
  def confirm_connection(token) when is_binary(token) do
    case post_setup("/connect", %{confirmation_token: token}, []) do
      {:ok, %{status: 200, body: %{"status" => "connected"}}} -> :ok
      {:ok, %{status: 200}} -> {:error, :invalid_portal_response}
      {:ok, %{status: status}} -> {:error, {:portal_status, status}}
      {:error, _reason} -> {:error, :portal_unavailable}
    end
  end

  @impl Zaq.UserPortal.ClientBehaviour
  def bind(bind_token, fingerprint) do
    if valid_bind_token?(bind_token) do
      case post_setup("/bind", %{fingerprint: fingerprint}, bearer(bind_token)) do
        {:ok, %{status: 200, body: body}} -> parse_binding(body)
        {:ok, %{status: status}} -> {:error, {:portal_status, status}}
        {:error, _reason} -> {:error, :portal_unavailable}
      end
    else
      {:error, :invalid_portal_response}
    end
  end

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp post_setup(path, payload, headers) do
    req_options()
    |> Keyword.merge(
      url: Zaq.UserPortal.base_url() <> path,
      json: payload,
      headers: headers,
      retry: false,
      redirect: false
    )
    |> Req.post()
  end

  defp parse_connection(
         %{
           "user" => %{"email" => email, "litellm_api_key" => key},
           "confirmation_token" => token,
           "installation_url" => url,
           "deploy_on_own_cluster" => own_cluster?
         } = body,
         request_bind_token?
       )
       when is_binary(email) and is_binary(key) and is_binary(token) and is_binary(url) and
              is_boolean(own_cluster?) do
    if Enum.all?([email, key, token, url], &(String.trim(&1) != "")) do
      connection = %{
        email: email,
        litellm_api_key: key,
        confirmation_token: token,
        installation_url: url,
        deploy_on_own_cluster: own_cluster?
      }

      bind_token = body["bind_token"]

      if request_bind_token? and valid_bind_token?(bind_token),
        do: {:ok, Map.put(connection, :bind_token, bind_token)},
        else: {:ok, connection}
    else
      {:error, :invalid_portal_response}
    end
  end

  defp parse_connection(_, _), do: {:error, :invalid_portal_response}

  defp valid_bind_token?(token) when is_binary(token) and byte_size(token) in 1..256,
    do: Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, token)

  defp valid_bind_token?(_), do: false

  defp parse_binding(%{
         "installation_id" => id,
         "enrollment_token" => token,
         "mode" => "automatic",
         "expires_at" => expires_at
       })
       when is_binary(id) and is_binary(token) and is_binary(expires_at) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, expires_at, 0} <- DateTime.from_iso8601(expires_at),
         true <- DateTime.after?(expires_at, DateTime.utc_now()) do
      {:ok, %{installation_id: id, token: token}}
    else
      _ -> {:error, :invalid_portal_response}
    end
  end

  defp parse_binding(_), do: {:error, :invalid_portal_response}

  defp installation_signals,
    do: %{machine_signals: MachineSignals.collect(), network: build_network_payload()}

  @impl Zaq.UserPortal.ClientBehaviour
  def update_email(_email, nil), do: {:error, :portal_sync_failed}

  def update_email(email, api_key) when is_binary(email) and is_binary(api_key) do
    base_url = Application.fetch_env!(:zaq, :user_portal_base_url)

    req_opts =
      [
        url: base_url <> "/account/email",
        json: %{email: email},
        headers: [{"authorization", "Bearer #{api_key}"}],
        retry: false
      ]
      |> Keyword.merge(req_options())

    case Req.patch(req_opts) do
      {:ok, %{status: 200}} ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning("User portal update_email returned #{status}: #{inspect(body)}")
        {:error, portal_error_code(status, body)}

      {:error, reason} ->
        Logger.warning("User portal update_email HTTP error: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp portal_error_code(400, %{"error" => "invalid_email"}), do: :invalid_email
  defp portal_error_code(400, _), do: :invalid_payload
  defp portal_error_code(401, _), do: :unauthorized
  defp portal_error_code(403, _), do: :account_suspended
  defp portal_error_code(409, _), do: :email_taken
  defp portal_error_code(422, _), do: :same_email
  defp portal_error_code(status, body), do: {status, body}

  defp fetch_onboarding_metadata(slug) do
    base_url = Application.fetch_env!(:zaq, :user_portal_base_url)

    req_opts =
      [url: base_url <> "/onboarding/#{slug}", retry: false]
      |> Keyword.merge(req_options())

    case Req.get(req_opts) do
      {:ok, %{status: 200, body: %{"message" => %{"message" => _, "metadata" => _} = msg}}} ->
        {:ok, msg}

      {:ok, %{status: status, body: body}} when status >= 500 ->
        Logger.warning("User portal metadata returned #{status}: #{inspect(body)}")
        :unavailable

      {:ok, _} ->
        :unavailable

      {:error, reason} ->
        Logger.warning("User portal metadata HTTP error: #{inspect(reason)}")
        :unavailable
    end
  end

  # Both requests pass `retry: false` so a single logical call makes exactly one
  # HTTP request — when the portal is unreachable we surface that immediately
  # rather than letting Req's default `:safe_transient` retry the GET several times.
  # Configured `req_options` are merged last and may override this if ever needed.
  defp req_options do
    :zaq
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:req_options, [])
  end

  defp build_network_payload do
    %{
      user_agent: build_user_agent(),
      accept_lang: system_locale(),
      timezone_offset_minutes: timezone_offset_minutes()
    }
  end

  defp build_user_agent do
    version = Application.spec(:zaq, :vsn) |> to_string()
    {_type, os} = :os.type()
    "ZaqApp/#{version} (#{os})"
  end

  defp system_locale do
    case System.get_env("LANG") || System.get_env("LC_ALL") || System.get_env("LC_MESSAGES") do
      nil -> nil
      lang -> lang |> String.split(".") |> List.first() |> String.replace("_", "-")
    end
  end

  defp timezone_offset_minutes do
    :calendar.local_time()
    |> NaiveDateTime.from_erl!()
    |> DateTime.from_naive!("local")
    |> Map.get(:utc_offset)
    |> div(60)
  rescue
    # from_erl!/from_naive! raise ArgumentError on invalid/ambiguous local time
    # or when the "local" time zone database is unavailable in this environment.
    ArgumentError -> nil
  end
end
