defmodule Zaq.UserPortal.ClientBehaviour do
  @moduledoc """
  Behaviour for the Zaq User Portal HTTP client.

  Production code resolves the implementation through
  `Application.get_env(:zaq, :user_portal_client, Zaq.UserPortal.Client)`, which
  lets tests substitute a `Mox` mock instead of stubbing HTTP plumbing.
  """

  @callback onboard_user(email :: String.t()) ::
              {:ok, %{litellm_api_key: String.t()}} | {:error, term()}

  @type connection :: %{
          required(:email) => String.t(),
          required(:litellm_api_key) => String.t(),
          required(:confirmation_token) => String.t(),
          required(:installation_url) => String.t(),
          required(:deploy_on_own_cluster) => boolean(),
          optional(:bind_token) => String.t()
        }

  @callback connect(portal_token :: String.t()) :: {:ok, connection()} | {:error, term()}
  @callback connect(portal_token :: String.t(), request_bind_token :: boolean()) ::
              {:ok, connection()} | {:error, term()}

  @callback confirm_connection(confirmation_token :: String.t()) :: :ok | {:error, term()}

  @callback bind(bind_token :: String.t(), fingerprint :: String.t()) ::
              {:ok, %{installation_id: String.t(), token: String.t()}} | {:error, term()}

  @callback fetch_onboarding(slug :: String.t()) :: {:ok, map()} | :unavailable

  @callback update_email(email :: String.t(), api_key :: String.t() | nil) ::
              :ok | {:error, term()}
end
