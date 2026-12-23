defmodule Zaq.Engine.ChannelConfig do
  @moduledoc """
  Engine-owned schema and persistence for channel connector configurations.
  Single-tenant: multiple named connector configs may share a provider.

  Provider defaults are applied on creation and resolved at runtime for older
  connectors. Settings edits preserve configured startup options unless explicitly
  replaced. Saved pairing identity and credential bindings are protected from
  ordinary edits; user-owned settings retain their replacement semantics.

  ## Kinds
  - `:data_source` — document source adapters (Google Drive, SharePoint, ...)
  - `:retrieval` — messaging platform adapters (Mattermost, Slack, Email, ...)
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query
  require Logger

  alias Zaq.Channels.AgentRouting
  alias Zaq.Channels.Bridge
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.ConnectorConfig.{LiveUpdates, Settings, WidgetSettings}
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Storage.VolumeConfig
  alias Zaq.Types.EncryptedString
  alias Zaq.Utils.ParseUtils

  @pairing_metadata_fields ~w(credential_document_id owner_id pairing_attempt account)a

  @smtp_provider "email:smtp"
  @imap_provider "email:imap"
  @valid_kinds ~w(data_source retrieval)
  @valid_providers ~w(mattermost slack teams google_drive sharepoint email:smtp email:imap telegram discord whatsapp disk web_widget)

  schema "channel_configs" do
    field :name, :string
    field :provider, :string
    field :kind, :string
    field :url, :string
    field :token, Zaq.Types.EncryptedString
    field :enabled, :boolean, default: true
    field :archived_at, :utc_datetime
    field :notification_default, :boolean, default: false
    field :settings, :map, default: %{}

    has_many :retrieval_channels, Zaq.Channels.RetrievalChannel,
      on_delete: :nothing,
      on_replace: :raise

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Validates connector fields; adapter_authentication is a trusted server option, never an input attribute."
  def changeset(config, attrs, opts \\ []) do
    config
    |> cast(attrs, [:name, :provider, :kind, :url, :token, :enabled, :settings])
    |> merge_saved_settings()
    |> validate_required([:name, :provider, :kind])
    |> validate_inclusion(:provider, @valid_providers)
    |> validate_inclusion(:kind, @valid_kinds)
    |> maybe_require_connection_fields(opts)
    |> maybe_validate_imap_settings()
    |> maybe_validate_disk_settings()
    |> maybe_validate_widget_settings()
    |> maybe_validate_live_updates()
    |> preserve_live_update_policy()
    |> maybe_require_widget_base_url_on_persist()
    |> maybe_validate_imap_smtp_dependency_on_persist()
    |> put_room_reply_policy()
    |> put_storage_mode()
    |> maybe_encrypt_token()
    |> reject_archived_reactivation()
  end

  defp put_storage_mode(changeset) do
    provider = get_field(changeset, :provider)
    settings = get_field(changeset, :settings)

    case Settings.normalize_storage_mode(provider, settings) do
      {:ok, normalized} ->
        put_change(changeset, :settings, normalized)

      {:error, :unsupported_storage_mode} ->
        add_error(changeset, :settings, "Unsupported WhatsApp storage mode.")
    end
  end

  defp maybe_validate_live_updates(changeset) do
    case fetch_change(changeset, :settings) do
      {:ok, %{"live_updates" => policy}} ->
        case LiveUpdates.normalize(policy) do
          {:ok, _policy} -> changeset
          {:error, _errors} -> add_error(changeset, :settings, "invalid streamed-update policy")
        end

      _ ->
        changeset
    end
  end

  # Policy edits have a dedicated locked Engine operation. Ordinary connector
  # forms may carry an older settings snapshot and must not overwrite that policy.
  # Inserts can already carry an ID, but have no persisted policy to preserve.
  defp preserve_live_update_policy(%{data: %{id: id}} = changeset) when not is_nil(id) do
    prepare_changes(changeset, fn
      %{action: :update} = changeset -> preserve_current_policy(changeset, id)
      changeset -> changeset
    end)
  end

  defp preserve_live_update_policy(changeset), do: changeset

  defp preserve_current_policy(changeset, id) do
    case fetch_change(changeset, :settings) do
      {:ok, settings} when is_map(settings) ->
        current = changeset.repo.get!(__MODULE__, id, lock: "FOR UPDATE")
        settings = Map.delete(settings, "live_updates")

        settings =
          case Map.fetch(current.settings || %{}, "live_updates") do
            {:ok, policy} -> Map.put(settings, "live_updates", policy)
            :error -> settings
          end

        put_change(changeset, :settings, settings)

      _ ->
        changeset
    end
  end

  @doc "Creates a connector with provider startup defaults applied before validation and persistence."
  @spec create(map(), keyword()) :: {:ok, %__MODULE__{}} | {:error, Ecto.Changeset.t()}
  def create(attrs, opts \\ []) do
    defaults = Settings.defaults(attrs[:provider] || attrs["provider"])
    key = if Map.has_key?(attrs, :provider), do: :settings, else: "settings"
    attrs = Map.update(attrs, key, defaults, &Settings.merge(defaults, &1))

    %__MODULE__{} |> changeset(attrs, opts) |> Zaq.Repo.insert()
  end

  defp merge_saved_settings(changeset) do
    case fetch_change(changeset, :settings) do
      {:ok, settings} when is_map(settings) or is_nil(settings) ->
        config = Map.put(changeset.data, :provider, get_field(changeset, :provider))

        changeset
        |> put_change(:settings, Settings.preserve(config, settings || %{}))
        |> preserve_pairing_metadata()

      _ ->
        changeset
    end
  end

  # These values are written by confirmation/binding operations, never by ordinary edits.
  defp preserve_pairing_metadata(%{data: %{id: id, settings: saved}} = changeset)
       when not is_nil(id) and is_map(saved) do
    Enum.reduce(@pairing_metadata_fields, changeset, fn field, acc ->
      key = Atom.to_string(field)
      settings = get_field(acc, :settings)
      previous = fetch_metadata(saved, field)

      changed? =
        Enum.any?([field, key], fn candidate ->
          supplied = Map.fetch(settings, candidate)
          supplied != :error and supplied != previous
        end)

      acc =
        if changed?,
          do:
            add_error(acc, :settings, "Connection identity cannot be changed through settings."),
          else: acc

      settings = Map.drop(settings, [field, key])

      settings =
        case previous do
          {:ok, value} -> Map.put(settings, key, value)
          :error -> settings
        end

      put_change(acc, :settings, settings)
    end)
  end

  defp preserve_pairing_metadata(changeset), do: changeset

  defp fetch_metadata(settings, field) do
    case Map.fetch(settings, Atom.to_string(field)) do
      :error -> Map.fetch(settings, field)
      value -> value
    end
  end

  # Reply admission remains validated independently of provider transport options.
  defp put_room_reply_policy(changeset) do
    case get_field(changeset, :settings) do
      nil -> put_room_reply_policy(changeset, %{})
      settings when is_map(settings) -> put_room_reply_policy(changeset, settings)
      _ -> changeset
    end
  end

  defp put_room_reply_policy(changeset, settings) do
    chat =
      case Map.get(settings, "jido_chat") do
        nil -> %{}
        value -> value
      end

    fallback = saved_room_reply_policy(changeset)

    cond do
      is_map(chat) ->
        policy = Map.get(chat, "room_reply_policy", fallback)
        policy = if is_nil(policy), do: fallback, else: policy

        put_valid_room_reply_policy(changeset, settings, chat, policy)

      not is_nil(fallback) ->
        add_error(changeset, :settings, "jido_chat must be a map")

      true ->
        changeset
    end
  end

  defp saved_room_reply_policy(changeset) do
    initial =
      get_in(Settings.defaults(get_field(changeset, :provider)), [
        "jido_chat",
        "room_reply_policy"
      ])

    Settings.jido_chat_setting(changeset.data, "room_reply_policy", initial)
  end

  defp put_valid_room_reply_policy(changeset, _settings, _chat, nil), do: changeset

  defp put_valid_room_reply_policy(changeset, settings, chat, policy)
       when policy in ["default", "mention_required"] do
    chat = Map.put(chat, "room_reply_policy", policy)
    put_change(changeset, :settings, Map.put(settings, "jido_chat", chat))
  end

  defp put_valid_room_reply_policy(changeset, _settings, _chat, _policy),
    do: add_error(changeset, :settings, "room_reply_policy must be default or mention_required")

  defp reject_archived_reactivation(changeset) do
    if get_field(changeset, :archived_at) && get_field(changeset, :enabled) do
      add_error(changeset, :enabled, "archived connectors cannot be reactivated")
    else
      changeset
    end
  end

  defp maybe_validate_widget_settings(changeset) do
    if get_field(changeset, :provider) == "web_widget" do
      case WidgetSettings.validate(get_field(changeset, :settings) || %{}) do
        :ok ->
          changeset

        {:error, reason} ->
          add_error(changeset, :settings, "invalid widget settings", validation: reason)
      end
    else
      changeset
    end
  end

  defp maybe_require_widget_base_url_on_persist(changeset) do
    if get_field(changeset, :provider) == "web_widget" do
      prepare_changes(changeset, &require_widget_base_url/1)
    else
      changeset
    end
  end

  defp require_widget_base_url(changeset) do
    if get_field(changeset, :enabled) and is_nil(Zaq.System.get_global_base_url()) do
      add_error(changeset, :enabled, "configure the global base URL before enabling",
        validation: :missing_global_base_url
      )
    else
      changeset
    end
  end

  @doc "Archives a connector without deleting its scoped identities or history references."
  def archive(%__MODULE__{archived_at: %DateTime{}} = config), do: {:ok, config}

  def archive(%__MODULE__{} = config) do
    config
    |> Ecto.Changeset.change(enabled: false, archived_at: DateTime.utc_now(:second))
    |> Zaq.Repo.update()
  end

  def to_runtime_config(nil), do: nil

  def to_runtime_config(%__MODULE__{} = config) do
    %{config | token: runtime_token(config.token)}
  end

  def to_runtime_config(config) when is_map(config) do
    config
    |> maybe_put_runtime_token(:token)
    |> maybe_put_runtime_token("token")
  end

  defp maybe_require_connection_fields(changeset, opts) do
    kind = get_field(changeset, :kind)

    case {kind, get_field(changeset, :provider),
          Keyword.get(opts, :adapter_authentication, false)} do
      {"retrieval", _provider, true} ->
        changeset
        |> maybe_put_placeholder(:url)
        |> maybe_put_placeholder(:token)

      {"data_source", _provider, _} ->
        changeset
        |> maybe_put_placeholder(:url)
        |> maybe_put_placeholder(:token)

      {"retrieval", "web_widget", _} ->
        changeset
        |> maybe_put_placeholder(:url)
        |> maybe_put_placeholder(:token)

      {_kind, @smtp_provider, _} ->
        validate_required(changeset, [:settings])

      {_kind, @imap_provider, _} ->
        validate_required(changeset, [:settings, :token])

      {_kind, _provider, _} ->
        validate_required(changeset, [:url, :token])
    end
  end

  defp maybe_put_placeholder(changeset, field) do
    case get_field(changeset, field) do
      nil -> put_change(changeset, field, "")
      _ -> changeset
    end
  end

  defp maybe_validate_imap_settings(changeset) do
    case get_field(changeset, :provider) do
      @imap_provider ->
        case extract_imap_mailboxes(get_field(changeset, :settings)) do
          {:ok, mailboxes} -> validate_imap_mailboxes(changeset, mailboxes)
          :error -> add_error(changeset, :settings, "imap.selected_mailboxes is required")
        end

      _ ->
        changeset
    end
  end

  defp maybe_validate_disk_settings(changeset) do
    case {get_field(changeset, :provider), get_field(changeset, :kind)} do
      {"disk", "data_source"} -> VolumeConfig.validate_changeset(changeset)
      _ -> changeset
    end
  end

  defp extract_imap_mailboxes(settings) when is_map(settings) do
    case Map.get(settings, "imap") do
      %{} = imap ->
        case Map.get(imap, "selected_mailboxes") do
          mailboxes when is_list(mailboxes) -> {:ok, mailboxes}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp extract_imap_mailboxes(_), do: :error

  defp validate_imap_mailboxes(changeset, mailboxes) do
    normalized =
      mailboxes
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if normalized == [] do
      add_error(changeset, :settings, "imap.selected_mailboxes must contain at least one mailbox")
    else
      changeset
    end
  end

  defp maybe_validate_imap_smtp_dependency_on_persist(changeset) do
    prepare_changes(changeset, fn persisted_changeset ->
      provider = get_field(persisted_changeset, :provider)
      enabled = get_field(persisted_changeset, :enabled)

      if provider == @imap_provider and enabled and not smtp_enabled?(persisted_changeset.repo) do
        add_error(
          persisted_changeset,
          :enabled,
          "email:imap requires an enabled email:smtp configuration"
        )
      else
        persisted_changeset
      end
    end)
  end

  defp smtp_enabled?(repo) do
    repo.exists?(
      from c in __MODULE__,
        where: c.provider == @smtp_provider and c.enabled and is_nil(c.archived_at)
    )
  end

  defp maybe_encrypt_token(changeset) do
    changeset
    |> force_loaded_token_change()
    |> encrypt_token_change()
  end

  defp maybe_put_runtime_token(config, key) do
    case Map.fetch(config, key) do
      {:ok, token} -> Map.put(config, key, runtime_token(token))
      :error -> config
    end
  end

  defp runtime_token(token) when is_binary(token) do
    case EncryptedString.decrypt(token) do
      {:ok, decrypted} ->
        decrypted

      {:error, reason} ->
        if EncryptedString.encrypted?(token) do
          Logger.warning("Channel config token decryption failed: #{inspect(reason)}")
        end

        token
    end
  end

  defp runtime_token(token), do: token

  defp force_loaded_token_change(changeset) do
    if changeset.data.__meta__.state == :loaded do
      case get_field(changeset, :token) do
        nil -> changeset
        token -> force_change(changeset, :token, token)
      end
    else
      changeset
    end
  end

  defp encrypt_token_change(changeset) do
    case get_change(changeset, :token) do
      token when token in [nil, ""] -> changeset
      token when is_binary(token) -> encrypt_token_value(changeset, token)
      _other -> changeset
    end
  end

  defp encrypt_token_value(changeset, token) do
    if EncryptedString.encrypted?(token) do
      changeset
    else
      case EncryptedString.encrypt(token) do
        {:ok, encrypted} -> put_change(changeset, :token, encrypted)
        {:error, reason} -> token_encryption_error(changeset, reason)
      end
    end
  end

  defp token_encryption_error(changeset, :missing_encryption_key) do
    add_error(changeset, :token, "could not be encrypted: missing SYSTEM_CONFIG_ENCRYPTION_KEY")
  end

  defp token_encryption_error(changeset, :invalid_encryption_key) do
    add_error(changeset, :token, "could not be encrypted: invalid SYSTEM_CONFIG_ENCRYPTION_KEY")
  end

  defp token_encryption_error(changeset, _reason) do
    add_error(changeset, :token, "could not be encrypted")
  end

  @doc """
  Returns enabled configs for a given kind (`:ingestion`, `:data_source`, or `:retrieval`),
  filtered to the given list of provider strings.
  """
  def list_enabled_by_kind(kind, providers) when kind in [:ingestion, :data_source, :retrieval] do
    kind_str = kind_to_config_kind(kind)
    providers = normalize_filter_providers(providers)

    __MODULE__
    |> where(
      [c],
      c.kind == ^kind_str and c.enabled == true and is_nil(c.archived_at) and
        (c.provider in ^providers or fragment("split_part(?, ':', 1)", c.provider) in ^providers)
    )
    |> Zaq.Repo.all()
  end

  @doc "Returns all enabled data source configs."
  def list_enabled_data_source_configs do
    __MODULE__
    |> where([c], c.kind == "data_source" and c.enabled == true and is_nil(c.archived_at))
    |> order_by([c], asc: c.provider, asc: c.name)
    |> Zaq.Repo.all()
  end

  @doc "Returns enabled receiving channel configs that can route incoming messages for a person channel platform."
  def list_incoming_routing_configs_for_platform(platform) when is_binary(platform) do
    platform
    |> list_person_channel_configs()
    |> Enum.filter(&(&1.enabled and incoming_routing_config?(&1, platform)))
  end

  def list_incoming_routing_configs_for_platform(_platform), do: []

  @doc "Communication connectors available for Person links, including disabled entries."
  @spec list_person_channel_configs(String.t(), pos_integer() | nil) :: [%__MODULE__{}]
  def list_person_channel_configs(platform, config_id \\ nil)

  def list_person_channel_configs(platform, config_id) when is_binary(platform) do
    config_id
    |> management_configs()
    |> Enum.filter(&person_channel_config_for_platform?(&1, platform))
  end

  def list_person_channel_configs(_, _), do: []

  @doc "Communication configuration targets, including disabled connectors and receiving scopes."
  def list_person_channel_targets(platform \\ nil, config_id \\ nil) do
    configs =
      if is_nil(platform),
        do: management_configs(config_id),
        else: list_person_channel_configs(platform, config_id)

    Enum.map(configs, fn config ->
      routing = Bridge.incoming_routing(config)

      %{
        platform: to_string(Bridge.provider_to_bridge_key(config.provider) || config.provider),
        incoming?: routing.incoming?,
        config: %__MODULE__{
          id: config.id,
          name: config.name,
          kind: config.kind,
          enabled: config.enabled
        },
        retrieval_channels:
          if(routing.incoming?, do: RetrievalChannel.list_by_config(config.id), else: []),
        topics: routing.topics
      }
    end)
  end

  defp management_configs(config_id) do
    query =
      from(c in __MODULE__,
        where: c.kind == "retrieval" and is_nil(c.archived_at),
        order_by: [asc: c.name, asc: c.id]
      )

    query = if is_nil(config_id), do: query, else: where(query, [c], c.id == ^config_id)

    query
    |> Zaq.Repo.all()
  end

  @doc "Checks whether an explicit connector can own a Person's communication link."
  @spec person_channel_connector?(String.t(), pos_integer()) :: boolean()
  def person_channel_connector?(platform, config_id)
      when is_integer(config_id) and config_id > 0 do
    case get(config_id) do
      %__MODULE__{kind: "retrieval", archived_at: nil} = config ->
        person_channel_config_for_platform?(config, platform)

      _ ->
        false
    end
  end

  def person_channel_connector?(_, _), do: false

  @doc "Resolves a new Person link's explicit origin or configuration-owned default."
  @spec resolve_person_channel_connector(String.t(), map() | nil) ::
          {:ok, pos_integer()} | {:error, term()}
  def resolve_person_channel_connector(platform, origin \\ nil)

  def resolve_person_channel_connector(platform, %{platform: platform, channel_config_id: id})
      when not is_nil(id) do
    with {:ok, id} <- ParseUtils.parse_int_strict(id),
         true <- person_channel_connector?(platform, id) do
      {:ok, id}
    else
      _ -> {:error, :connector_mismatch}
    end
  end

  def resolve_person_channel_connector("email", _origin) do
    with {:ok, config} <- resolve_notification_smtp(enabled: false), do: {:ok, config.id}
  end

  def resolve_person_channel_connector(_, _), do: {:error, :connector_mismatch}

  @doc "Whether a communication connector can receive this platform, independently of enabled state."
  @spec incoming_routing_config?(%__MODULE__{}, String.t()) :: boolean()
  def incoming_routing_config?(%__MODULE__{kind: "retrieval"} = config, platform) do
    person_channel_config_for_platform?(config, platform) and
      Bridge.incoming_routing(config).incoming?
  end

  def incoming_routing_config?(_, _), do: false

  defp person_channel_config_for_platform?(config, platform) do
    (Bridge.provider_to_bridge_key(config.provider) || config.provider) |> to_string() == platform
  end

  defp normalize_filter_providers(providers) when is_list(providers) do
    providers
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_filter_providers(_providers), do: []

  defp kind_to_config_kind(:ingestion), do: "data_source"
  defp kind_to_config_kind(kind), do: Atom.to_string(kind)

  def get_by_provider(provider) do
    case resolve_by_provider(provider) do
      {:ok, config} -> config
      {:error, _} -> nil
    end
  end

  @doc "Designates a live SMTP connector for unscoped notification delivery."
  def set_default_smtp_connector(id) when is_integer(id) and id > 0 do
    Zaq.Repo.transaction(fn ->
      Zaq.Repo.query!("SELECT pg_advisory_xact_lock($1)", [7_681_901])

      case get(id) do
        %__MODULE__{provider: @smtp_provider, enabled: true, archived_at: nil} ->
          __MODULE__
          |> where([c], c.provider == @smtp_provider and c.notification_default)
          |> Zaq.Repo.update_all(set: [notification_default: false])

          __MODULE__
          |> where([c], c.id == ^id)
          |> Zaq.Repo.update_all(set: [notification_default: true])

          get(id)

        _ ->
          Zaq.Repo.rollback(:connector_mismatch)
      end
    end)
  end

  def set_default_smtp_connector(_), do: {:error, :connector_mismatch}

  @doc "Resolves the SMTP default or sole connector; management may include disabled senders."
  def resolve_notification_smtp(opts \\ []) do
    defaults =
      __MODULE__
      |> where(
        [c],
        c.provider == @smtp_provider and c.notification_default
      )
      |> limit(2)
      |> Zaq.Repo.all()

    case defaults do
      [config] ->
        available_smtp_default(config, opts)

      [] ->
        case list_by_provider(@smtp_provider) do
          [config] -> available_smtp_default(config, opts)
          [] -> {:error, :not_found}
          _ -> {:error, :ambiguous_connector}
        end

      _ ->
        {:error, :ambiguous_connector}
    end
  end

  defp available_smtp_default(config, opts) do
    if is_nil(config.archived_at) and config.kind == "retrieval" and
         (config.enabled or not Keyword.get(opts, :enabled, true)),
       do: {:ok, config},
       else: {:error, :missing_default_smtp_connector}
  end

  @doc "Selects one enabled connector by ID, or only if the provider is unambiguous."
  @spec resolve_by_provider(String.t(), pos_integer() | nil) ::
          {:ok, struct()} | {:error, :not_found | :connector_mismatch | :ambiguous_connector}
  def resolve_by_provider(provider, config_id \\ nil)

  def resolve_by_provider(provider, nil) when is_binary(provider) do
    case __MODULE__
         |> where([c], c.provider == ^provider and is_nil(c.archived_at))
         |> limit(2)
         |> Zaq.Repo.all() do
      [%__MODULE__{enabled: true} = config] -> {:ok, config}
      [] -> {:error, :not_found}
      [%__MODULE__{}] -> {:error, :not_found}
      _ -> {:error, :ambiguous_connector}
    end
  end

  def resolve_by_provider(provider, config_id)
      when is_binary(provider) and is_integer(config_id) and config_id > 0 do
    case get(config_id) do
      %__MODULE__{provider: ^provider, enabled: true, archived_at: nil} = config ->
        {:ok, config}

      %__MODULE__{provider: ^provider, archived_at: %DateTime{}} ->
        {:error, :not_found}

      %__MODULE__{} ->
        {:error, :connector_mismatch}

      nil ->
        {:error, :not_found}
    end
  end

  def resolve_by_provider(_, _), do: {:error, :not_found}

  @doc "Returns a config by primary key, including disabled entries."
  def get(id) when is_integer(id) and id > 0 do
    Zaq.Repo.get(__MODULE__, id)
  end

  def get(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {parsed, ""} when parsed > 0 -> get(parsed)
      _ -> nil
    end
  end

  def get(_id), do: nil

  @doc "Returns a config for `provider`, including disabled entries."
  def get_any_by_provider(provider) do
    unique_config(where(__MODULE__, [c], c.provider == ^provider and is_nil(c.archived_at)))
  end

  @doc "Lists live (non-archived) connectors of a provider, including disabled entries."
  def list_by_provider(provider) when is_binary(provider) do
    __MODULE__
    |> where([c], c.provider == ^provider and is_nil(c.archived_at))
    |> order_by([c], asc: c.id)
    |> Zaq.Repo.all()
  end

  defp unique_config(query) do
    case query |> limit(2) |> Zaq.Repo.all() do
      [config] -> config
      _ -> nil
    end
  end

  @doc """
  Upserts a provider config.

  `attrs` can include any ChannelConfig fields; provider is always forced to the
  function argument.
  """
  def upsert_by_provider(provider, attrs, opts \\ [])
      when is_binary(provider) and is_map(attrs) do
    attrs = Map.put(attrs, :provider, provider)

    case __MODULE__
         |> where([c], c.provider == ^provider and is_nil(c.archived_at))
         |> limit(2)
         |> Zaq.Repo.all() do
      [] ->
        create(attrs, opts)

      [%__MODULE__{} = config] ->
        config
        |> changeset(attrs, opts)
        |> Zaq.Repo.update()

      _ ->
        {:error, :ambiguous_connector}
    end
  end

  @doc """
  Returns the enabled ChannelConfig for a given provider and platform-specific
  channel ID, by joining through retrieval_channels. Returns nil if not found.

  Both `provider` and `channel_id` are required to avoid collisions: two
  different providers may share the same channel ID string.
  """
  def get_by_channel_id(provider, channel_id, config_id \\ nil) do
    query =
      Zaq.Channels.RetrievalChannel
      |> join(:inner, [r], c in __MODULE__, on: r.channel_config_id == c.id)
      |> where(
        [r, c],
        r.channel_id == ^channel_id and c.provider == ^provider and is_nil(c.archived_at)
      )
      |> select([_r, c], c)

    query =
      if is_nil(config_id),
        do: query,
        else: where(query, [_r, c], c.id == ^config_id)

    case unique_config(query) do
      %__MODULE__{enabled: true} = config -> config
      _ -> nil
    end
  end

  @doc "Returns jido_chat settings map for a channel config."
  defdelegate jido_chat_settings(config), to: Settings

  @doc "Returns a single jido_chat setting by key."
  defdelegate jido_chat_setting(config, key, default \\ nil), to: Settings

  @doc "Returns bot name from jido_chat settings."
  defdelegate jido_chat_bot_name(config), to: Settings

  @doc "Returns bot user id from jido_chat settings."
  defdelegate jido_chat_bot_user_id(config), to: Settings

  @doc "Returns imap settings map for an email:imap config."
  defdelegate imap_settings(config), to: Settings

  @doc "Returns selected mailboxes for email:imap config."
  defdelegate imap_selected_mailboxes(config), to: Settings

  @doc "Returns provider-level default configured agent id from the routing-rule table."
  def get_provider_default_agent_id(config) do
    config
    |> get_provider_agent_choice()
    |> agent_choice_id()
  end

  defp agent_choice_id(nil), do: nil
  defp agent_choice_id(choice) when is_integer(choice), do: choice

  defp agent_choice_id(choice) do
    if choice == AgentRouting.none_value(), do: nil, else: choice
  end

  @doc "Returns provider-level agent routing choice, including NONE when configured."
  def get_provider_agent_choice(%__MODULE__{id: id}) when is_integer(id) do
    case IncomingMessageRouting.get_rule(%{channel_config_id: id}) do
      %{routing_mode: :none} -> AgentRouting.none_value()
      %{routing_mode: :agent, configured_agent_id: configured_agent_id} -> configured_agent_id
      _ -> nil
    end
  end

  def get_provider_agent_choice(_config), do: nil

  @doc "Sets or clears provider-level default configured agent id in settings."
  def set_provider_default_agent_id(%__MODULE__{} = config, agent_id) do
    rule =
      cond do
        agent_id in [AgentRouting.none_value(), "none", :none] ->
          %{channel_config_id: config.id, routing_mode: :none}

        is_nil(ParseUtils.parse_optional_int(agent_id)) ->
          %{channel_config_id: config.id, routing_mode: :clear}

        true ->
          %{
            channel_config_id: config.id,
            routing_mode: :agent,
            configured_agent_id: ParseUtils.parse_optional_int(agent_id)
          }
      end

    case dispatch_incoming_routing_rules([rule]) do
      {:ok, _result} -> {:ok, config}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch_incoming_routing_rules(rules) do
    %{rules: rules, raw_errors: true}
    |> Event.new(:engine, opts: [action: :upsert_incoming_message_routing_rules])
    |> NodeRouter.dispatch()
    |> Map.get(:response)
  end
end
