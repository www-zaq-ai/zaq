defmodule Zaq.Engine.Connect.Credential do
  @moduledoc """
  Provider-scoped reusable credential configuration.

  Personal policy defaults to disabled and is independent of legacy `user_level`.
  `secret_binding: :configuration` preserves legacy JWT private-key validation;
  explicit `:grant` mode allows that key to be supplied on credential-bound grants.
  JWT issuer, key ID and authentication profile remain configuration requirements.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Zaq.Engine.Connect.OAuth.Registry, as: OAuthBehaviourRegistry
  alias Zaq.Utils.Map, as: MapUtils

  @auth_kinds ~w(api_key oauth2 jwt_bearer none)
  @request_formats ~w(bearer raw)

  schema "connect_credentials" do
    field :name, :string
    field :provider, :string
    field :gateway_managed, :boolean, default: false
    field :auth_kind, :string
    field :user_level, :boolean, default: false

    field :personal_credential_policy, Ecto.Enum,
      values: [:disabled, :optional, :required],
      default: :disabled

    field :secret_binding, Ecto.Enum, values: [:configuration, :grant], default: :configuration
    field :request_format, :string, default: "bearer"
    field :metadata, :map, default: %{}, redact: true

    field :client_id, :string
    field :client_secret, Zaq.Types.EncryptedString, redact: true
    field :scopes, {:array, :string}, default: []
    field :issuer, :string
    field :private_key, Zaq.Types.EncryptedString, redact: true
    field :key_id, :string

    field :api_key, Zaq.Types.EncryptedString, redact: true
    field :expires_at, :utc_datetime

    has_many :grants, Zaq.Engine.Connect.Grant, foreign_key: :credential_id

    timestamps(type: :utc_datetime)
  end

  @required_fields ~w(name provider auth_kind request_format user_level metadata)a
  @optional_fields ~w(client_id client_secret scopes api_key expires_at issuer private_key key_id personal_credential_policy secret_binding)a

  @type t :: %__MODULE__{
          id: integer() | nil,
          name: String.t() | nil,
          provider: String.t() | nil,
          gateway_managed: boolean(),
          auth_kind: String.t() | nil,
          user_level: boolean() | nil,
          personal_credential_policy: :disabled | :optional | :required,
          secret_binding: :configuration | :grant,
          request_format: String.t() | nil,
          metadata: map() | nil,
          client_id: String.t() | nil,
          client_secret: String.t() | nil,
          scopes: [String.t()] | nil,
          issuer: String.t() | nil,
          private_key: String.t() | nil,
          key_id: String.t() | nil,
          api_key: String.t() | nil,
          expires_at: DateTime.t() | nil,
          grants: [Zaq.Engine.Connect.Grant.t()] | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @doc "Whether the configuration admits personal grants, independent of authentication kind."
  @spec personal_grants_enabled?(t()) :: boolean()
  def personal_grants_enabled?(%__MODULE__{} = credential),
    do:
      credential.secret_binding == :grant and
        credential.personal_credential_policy in [:optional, :required]

  @doc "Explicit secret-bearing OAuth candidate projection for internal encrypted staging only."
  @spec oauth_configuration_attrs(t()) :: map()
  def oauth_configuration_attrs(%__MODULE__{} = credential) do
    credential
    |> Map.take(@required_fields ++ @optional_fields)
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  @doc "Restores an internal candidate through this schema's configuration validation."
  @spec restore_oauth_configuration(String.t() | nil) ::
          {:ok, t()} | {:error, :invalid_configuration}
  def restore_oauth_configuration(serialized) when is_binary(serialized) do
    with {:ok, attrs} when is_map(attrs) <- Jason.decode(serialized),
         changeset = changeset(%__MODULE__{}, attrs),
         true <- changeset.valid? do
      {:ok, apply_changes(changeset)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def restore_oauth_configuration(_), do: {:error, :invalid_configuration}

  def changeset(credential, attrs) do
    credential
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required([
      :name,
      :provider,
      :auth_kind,
      :request_format,
      :personal_credential_policy,
      :secret_binding
    ])
    |> validate_inclusion(:auth_kind, @auth_kinds)
    |> validate_inclusion(:request_format, @request_formats)
    |> validate_length(:name, min: 2, max: 255)
    |> validate_length(:provider, min: 2, max: 255)
    |> validate_gateway_configuration()
    |> validate_auth_fields()
    |> unique_constraint(:name)
    |> check_constraint(:personal_credential_policy,
      name: :connect_credentials_personal_policy_check
    )
    |> check_constraint(:secret_binding, name: :connect_credentials_secret_binding_check)
    |> check_constraint(:auth_kind, name: :connect_credentials_no_auth_check)
  end

  defp validate_gateway_configuration(%Ecto.Changeset{data: %{gateway_managed: true}} = changeset) do
    changeset
    |> validate_inclusion(:auth_kind, ["api_key"])
    |> validate_inclusion(:secret_binding, [:configuration])
    |> validate_inclusion(:personal_credential_policy, [:disabled])
    |> validate_inclusion(:user_level, [false])
    |> validate_gateway_provider()
  end

  defp validate_gateway_configuration(changeset), do: changeset

  defp validate_gateway_provider(%Ecto.Changeset{data: %{id: nil}} = changeset), do: changeset

  defp validate_gateway_provider(changeset) do
    validate_change(changeset, :provider, fn :provider, _ ->
      [provider: "cannot change for a gateway-managed credential"]
    end)
  end

  defp validate_auth_fields(changeset) do
    case get_field(changeset, :auth_kind) do
      "oauth2" ->
        changeset
        |> validate_required([:client_id])
        |> validate_length(:client_id, min: 2, max: 255)
        |> validate_oauth_behaviour()

      "api_key" ->
        changeset

      "jwt_bearer" ->
        changeset
        |> validate_required([:issuer, :key_id])
        |> validate_configuration_private_key()
        |> validate_length(:issuer, min: 2, max: 255)
        |> validate_length(:key_id, min: 2, max: 255)
        |> validate_metadata_auth_profile()

      "none" ->
        changeset
        |> validate_no_auth_contract()

      _ ->
        changeset
    end
  end

  defp validate_configuration_private_key(changeset) do
    if get_field(changeset, :secret_binding) == :grant,
      do: changeset,
      else: validate_required(changeset, [:private_key])
  end

  defp validate_oauth_behaviour(changeset) do
    metadata = get_field(changeset, :metadata) || %{}
    profile = MapUtils.read_any(metadata, ["auth_profile", :auth_profile])

    if OAuthBehaviourRegistry.registered?(profile) do
      changeset
    else
      add_error(changeset, :metadata, "auth_profile is not a registered OAuth behaviour")
    end
  end

  defp validate_metadata_auth_profile(changeset) do
    metadata = get_field(changeset, :metadata) || %{}
    profile = MapUtils.read_any(metadata, ["auth_profile_id", :auth_profile_id])
    subject = MapUtils.read_any(metadata, ["subject", :subject])

    if profile in ["service_account", "domain_delegated_service_account"] do
      validate_delegation_subject(changeset, profile, subject)
    else
      add_error(
        changeset,
        :metadata,
        "auth_profile_id must be service_account or domain_delegated_service_account"
      )
    end
  end

  defp validate_delegation_subject(changeset, "domain_delegated_service_account", subject) do
    if is_binary(subject) and String.trim(subject) != "" do
      changeset
    else
      add_error(changeset, :metadata, "subject is required for domain_delegated_service_account")
    end
  end

  defp validate_delegation_subject(changeset, _profile, _subject), do: changeset

  defp validate_no_auth_contract(changeset) do
    invalid? =
      get_field(changeset, :personal_credential_policy) != :disabled or
        get_field(changeset, :secret_binding) != :configuration or
        Enum.any?([:api_key, :client_id, :client_secret, :private_key], fn field ->
          not is_nil(get_field(changeset, field))
        end)

    if invalid?,
      do: add_error(changeset, :auth_kind, "none requires disabled, secret-free configuration"),
      else: changeset
  end
end
