defmodule Zaq.System do
  @moduledoc """
  Context for persistent system configuration stored in the database.
  Replaces environment-variable-based configuration for settings that should
  be managed at runtime from the back office.
  """

  use Boundary,
    top_level?: true,
    check: [out: false],
    exports: [AIProviderCredential, OperationModelConfig, WebBrowsingConfig]

  import Ecto.Query

  alias Zaq.Accounts.BOAuthorization
  alias Zaq.Agent.ProviderModels
  alias Zaq.Agent.ProviderSpec
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Engine.Connect.Grant
  alias Zaq.Engine.IncomingMessageRouting
  alias Zaq.Engine.Telemetry.Collector
  alias Zaq.Event
  alias Zaq.Ingestion.Chunk
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.System.{AIProviderCredential, AIProviderCredentialConfiguration}
  alias Zaq.System.Config
  alias Zaq.System.EmbeddingConfig
  alias Zaq.System.GrpcConfig
  alias Zaq.System.HttpAuthorizationSchemes
  alias Zaq.System.HttpCredentialProvider
  alias Zaq.System.HttpCredentialProviderRef
  alias Zaq.System.ImageToTextConfig
  alias Zaq.System.OperationModelConfig
  alias Zaq.System.OutboundHttpPolicy
  alias Zaq.System.PeopleAccessConfig
  alias Zaq.System.RetrievalConfig
  alias Zaq.System.TelemetryConfig
  alias Zaq.System.WebBrowsingConfig
  alias Zaq.Types.EncryptedString
  alias Zaq.Utils.Map, as: MapUtils
  alias Zaq.Utils.ParseUtils

  @telemetry_fields ~w(
    capture_infra_metrics
    request_duration_threshold_ms
    repo_query_duration_threshold_ms
    no_answer_alert_threshold_percent
    conversation_response_sla_ms
  )
  @embedding_read_fields ~w(credential_id model dimension chunk_min_tokens chunk_max_tokens)
  @embedding_write_fields ~w(credential_id model dimension chunk_min_tokens chunk_max_tokens)
  @image_to_text_read_fields ~w(credential_id model)
  @image_to_text_write_fields ~w(credential_id model)
  @global_base_url_key "system.global.base_url"
  @system_language_key "system.global.language"
  @system_timezone_key "system.global.timezone"
  @grpc_max_message_bytes_key "system.global.grpc_max_message_bytes"
  @confidentiality_levels [:classification_level, :clearance_level]
  @confidentiality_types %{
    classification_level: :integer,
    clearance_level: :integer,
    version: :integer
  }
  @max_confidentiality_version 9_223_372_036_854_775_807
  @outbound_http_policy_fields ~w(
    enabled
    block_loopback
    block_private_networks
    block_link_local
    block_cloud_metadata
    block_carrier_grade_nat
    block_multicast
    block_unspecified
    block_reserved
    block_ipv6_unique_local
    blacklisted_hosts
    blacklisted_ips
    blacklisted_cidrs
    allowed_methods
    allowed_ports
    max_timeout_ms
    max_response_bytes
    follow_redirects
  )
  @custom_authorization_schemes_field "custom_authorization_schemes"

  @skill_resource_prefix "system.agent_skills.resources"
  @web_browsing_prefix "system.web_browsing"
  @web_browsing_fields ~w(allowed_domains provider config_id scope_id folder_id folder_path)a
  # ── Generic key/value ─────────────────────────────────────────────────

  @doc "Returns the stored value for `key`, or `nil`. Options are passed to the Repo."
  def get_config(key, opts \\ []) do
    case Repo.get_by(Config, [key: key], opts) do
      nil -> nil
      row -> row.value
    end
  end

  @doc """
  Reads independent confidentiality defaults, initially zero when absent.

  Malformed persisted values are errors, never permissive fallbacks.
  """
  @spec get_confidentiality_defaults() ::
          {:ok, %{classification_level: non_neg_integer(), clearance_level: non_neg_integer()}}
          | {:error, :invalid_confidentiality_defaults}
  def get_confidentiality_defaults do
    with {:ok, defaults} <- versioned_confidentiality_defaults() do
      {:ok, Map.take(defaults, @confidentiality_levels)}
    end
  end

  @doc "Reads the committed defaults and their version under Back Office view authority."
  def read_confidentiality_defaults(actor) do
    with {:ok, _user} <- BOAuthorization.authorize(actor, :view_resource_policies) do
      versioned_confidentiality_defaults()
    end
  end

  @doc "Atomically replaces both defaults under Back Office authority at the expected version."
  def update_confidentiality_defaults(actor, expected_version, attrs)
      when is_integer(expected_version) and is_map(attrs) and not is_struct(attrs) do
    with {:ok, user} <- BOAuthorization.authorize(actor, :manage_confidentiality_defaults) do
      Repo.transact(fn -> write_confidentiality_defaults(user.id, expected_version, attrs) end)
    end
  end

  def update_confidentiality_defaults(_, _, _), do: {:error, :invalid_request}

  defp write_confidentiality_defaults(actor_id, expected_version, attrs) do
    # The lock also serializes first writes when no defaults rows exist yet.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "system.confidentiality"
    ])

    with {:ok, previous} <- versioned_confidentiality_defaults(),
         true <- previous.version == expected_version || {:error, :conflict},
         {:ok, defaults} <-
           validate_confidentiality_defaults(Map.put(attrs, :version, previous.version + 1)),
         {:ok, _} <-
           set_config(confidentiality_key(:classification_level), defaults.classification_level),
         {:ok, _} <- set_config(confidentiality_key(:clearance_level), defaults.clearance_level),
         {:ok, _} <- set_config(confidentiality_key(:version), defaults.version),
         {:ok, _} <- insert_confidentiality_audit(actor_id, previous, defaults) do
      {:ok, defaults}
    end
  end

  defp insert_confidentiality_audit(actor_id, previous, defaults) do
    with {:ok, value} <-
           Jason.encode(%{
             actor_id: actor_id,
             target: "system.confidentiality",
             before: previous,
             after: defaults
           }) do
      %Config{}
      |> Config.changeset(%{
        key: "system.confidentiality.audit.#{defaults.version}",
        value: value
      })
      |> Repo.insert()
      |> case do
        {:ok, _} = result -> result
        {:error, _} -> {:error, :resource_policies_unavailable}
      end
    end
  end

  defp versioned_confidentiality_defaults do
    fields = [:version | @confidentiality_levels]
    keys = Enum.map(fields, &confidentiality_key/1)
    rows = Repo.all(from c in Config, where: c.key in ^keys, select: {c.key, c.value})
    values = Map.new(rows)

    fields
    |> Map.new(&{&1, Map.get(values, confidentiality_key(&1), 0)})
    |> validate_confidentiality_defaults()
  end

  defp confidentiality_key(field), do: "system.confidentiality.#{field}"

  defp validate_confidentiality_defaults(params) do
    fields = [:version | @confidentiality_levels]

    changeset =
      {%{}, @confidentiality_types}
      |> Ecto.Changeset.cast(params, fields, empty_values: [])
      |> Ecto.Changeset.validate_required(fields)
      |> Ecto.Changeset.validate_number(:classification_level,
        greater_than_or_equal_to: 0,
        less_than_or_equal_to: 2_147_483_647
      )
      |> Ecto.Changeset.validate_number(:clearance_level,
        greater_than_or_equal_to: 0,
        less_than_or_equal_to: 2_147_483_647
      )
      |> Ecto.Changeset.validate_number(:version,
        greater_than_or_equal_to: 0,
        less_than_or_equal_to: @max_confidentiality_version
      )

    case Ecto.Changeset.apply_action(changeset, :validate) do
      {:ok, defaults} -> {:ok, defaults}
      {:error, _changeset} -> {:error, :invalid_confidentiality_defaults}
    end
  end

  @doc """
  Upserts a single config entry.

  Use `empty_values: []` to preserve an empty string on insert. Other options
  are passed to the Repo.
  """
  def set_config(key, value, opts \\ []) do
    string_value = to_string(value)
    {cast_opts, repo_opts} = Keyword.split(opts, [:empty_values])
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    %Config{}
    |> Config.changeset(%{key: key, value: string_value}, cast_opts)
    |> Repo.insert(
      Keyword.merge(repo_opts,
        on_conflict: [set: [value: string_value, updated_at: now]],
        conflict_target: :key
      )
    )
  end

  @doc "Returns the validated gRPC byte limit, defaulting to 64 MiB only when absent."
  @spec get_grpc_max_message_bytes() :: {:ok, pos_integer()} | {:error, atom()}
  def get_grpc_max_message_bytes do
    case Repo.get_by(Config, key: @grpc_max_message_bytes_key) do
      nil -> {:ok, GrpcConfig.default_max_message_bytes()}
      config -> GrpcConfig.from_storage(config.value)
    end
  end

  @doc "Saves a whole-MiB gRPC limit as bytes. Each Engine must restart to apply it."
  @spec set_grpc_max_message_mib(term()) :: :ok | {:error, term()}
  def set_grpc_max_message_mib(mib) do
    with {:ok, bytes} <- GrpcConfig.from_mib(mib),
         {:ok, _config} <- set_config(@grpc_max_message_bytes_key, bytes) do
      :ok
    end
  end

  @doc "Returns the global agent ID, or nil; `include_none: true` distinguishes an explicit None rule."
  @spec get_global_default_agent_id(keyword()) :: integer() | nil | :none
  def get_global_default_agent_id(opts \\ []) do
    case IncomingMessageRouting.get_rule(%{}) do
      %{routing_mode: :agent, configured_agent_id: configured_agent_id} -> configured_agent_id
      %{routing_mode: :none} -> if Keyword.get(opts, :include_none, false), do: :none
      _ -> nil
    end
  end

  @doc "Sets or clears globally configured default agent id."
  @spec set_global_default_agent_id(integer() | String.t() | nil) :: :ok | {:error, term()}
  def set_global_default_agent_id(agent_id) do
    rule =
      case ParseUtils.parse_optional_int(agent_id, nil) do
        nil -> %{routing_mode: :clear}
        id -> %{routing_mode: :agent, configured_agent_id: id}
      end

    case dispatch_incoming_routing_rules([rule]) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch_incoming_routing_rules(rules) do
    %{rules: rules, raw_errors: true}
    |> Event.new(:engine, opts: [action: :upsert_incoming_message_routing_rules])
    |> NodeRouter.dispatch()
    |> Map.get(:response)
  end

  @doc "Returns globally configured base URL, or nil when unset."
  @spec get_global_base_url() :: String.t() | nil
  def get_global_base_url do
    case get_config(@global_base_url_key) do
      nil -> nil
      "" -> nil
      value -> value
    end
  end

  @doc "Sets or clears globally configured base URL."
  @spec set_global_base_url(String.t() | nil) :: :ok | {:error, term()}
  def set_global_base_url(base_url) do
    value = if is_binary(base_url), do: String.trim(base_url), else: ""

    case set_config(@global_base_url_key, value) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns the configured system language, or \"en\" by default."
  @spec get_system_language() :: String.t()
  def get_system_language do
    get_config(@system_language_key) || "en"
  end

  @doc "Sets the system language."
  @spec set_system_language(String.t()) :: :ok | {:error, term()}
  def set_system_language(language) do
    case set_config(@system_language_key, language) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns the configured system timezone, or nil by default."
  @spec get_system_timezone() :: String.t() | nil
  def get_system_timezone do
    case get_config(@system_timezone_key) do
      nil -> nil
      "" -> nil
      value -> value
    end
  end

  @doc "Sets the system timezone."
  @spec set_system_timezone(String.t() | nil) :: :ok | {:error, term()}
  def set_system_timezone(timezone) do
    value = if is_binary(timezone), do: String.trim(timezone), else: ""

    case set_config(@system_timezone_key, value) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns the global default data-source location for new skill resources."
  def get_skill_resource_config do
    %{
      provider: blank_to_nil(get_config("#{@skill_resource_prefix}.provider")),
      config_id: parse_optional_int_config("#{@skill_resource_prefix}.config_id"),
      scope_id: blank_to_nil(get_config("#{@skill_resource_prefix}.scope_id")),
      folder_id: blank_to_nil(get_config("#{@skill_resource_prefix}.folder_id")),
      folder_path: blank_to_nil(get_config("#{@skill_resource_prefix}.folder_path"))
    }
  end

  @doc "Persists the global default data-source location for new skill resources."
  def save_skill_resource_config(attrs) when is_map(attrs) do
    config = normalize_skill_resource_config(attrs)

    Enum.each(config, fn {field, value} ->
      set_config("#{@skill_resource_prefix}.#{field}", value || "")
    end)

    {:ok, get_skill_resource_config()}
  end

  defp normalize_skill_resource_config(attrs) do
    %{
      provider: blank_to_nil(Map.get(attrs, :provider) || Map.get(attrs, "provider")),
      config_id:
        ParseUtils.parse_optional_int(
          Map.get(attrs, :config_id) || Map.get(attrs, "config_id"),
          nil
        ),
      scope_id: blank_to_nil(Map.get(attrs, :scope_id) || Map.get(attrs, "scope_id")),
      folder_id: blank_to_nil(Map.get(attrs, :folder_id) || Map.get(attrs, "folder_id")),
      folder_path: blank_to_nil(Map.get(attrs, :folder_path) || Map.get(attrs, "folder_path"))
    }
  end

  defp parse_optional_int_config(key), do: ParseUtils.parse_optional_int(get_config(key), nil)

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: value

  # ── Web browsing ───────────────────────────────────────────────────────

  @doc "Reads the global browser policy and screenshot destination in one query."
  @spec get_web_browsing_config() :: {:ok, WebBrowsingConfig.t()} | {:error, term()}
  def get_web_browsing_config do
    with {:ok, config} <- read_web_browsing_config(),
         :ok <- validate_web_browsing_source(config) do
      {:ok, config}
    end
  end

  @doc "Validates and atomically persists the global browser settings."
  @spec save_web_browsing_config(map()) :: {:ok, WebBrowsingConfig.t()} | {:error, term()}
  def save_web_browsing_config(attrs) when is_map(attrs) and not is_struct(attrs) do
    with {:ok, current} <- read_web_browsing_config(),
         {:ok, config} <-
           current
           |> WebBrowsingConfig.changeset(attrs)
           |> Ecto.Changeset.apply_action(:validate),
         :ok <- validate_web_browsing_source(config) do
      persist_web_browsing_config(config)
    end
  end

  def save_web_browsing_config(_attrs), do: {:error, :invalid_web_browsing_config}

  defp persist_web_browsing_config(config) do
    multi =
      Enum.reduce(@web_browsing_fields, Ecto.Multi.new(), fn field, multi ->
        Ecto.Multi.run(multi, field, fn _repo, _changes ->
          set_config(web_browsing_key(field), Map.get(config, field) || "")
        end)
      end)

    case Repo.transaction(multi) do
      {:ok, _} -> {:ok, config}
      {:error, _field, reason, _changes} -> {:error, reason}
    end
  end

  defp read_web_browsing_config do
    keys = Enum.map(@web_browsing_fields, &web_browsing_key/1)

    attrs =
      from(c in Config, where: c.key in ^keys, select: {c.key, c.value})
      |> Repo.all()
      |> Map.new(fn {key, value} ->
        {key |> String.split(".") |> List.last(), value}
      end)

    case WebBrowsingConfig.changeset(%WebBrowsingConfig{}, attrs)
         |> Ecto.Changeset.apply_action(:validate) do
      {:ok, config} -> {:ok, config}
      {:error, changeset} -> {:error, {:invalid_web_browsing_config, changeset}}
    end
  end

  defp web_browsing_key(:allowed_domains), do: "#{@web_browsing_prefix}.allowed_domains"
  defp web_browsing_key(field), do: "#{@web_browsing_prefix}.screenshots.#{field}"

  defp validate_web_browsing_source(%WebBrowsingConfig{provider: nil}), do: :ok

  defp validate_web_browsing_source(%WebBrowsingConfig{provider: provider, config_id: id}) do
    case ChannelConfig.get(id) do
      %ChannelConfig{provider: ^provider, enabled: true, kind: "data_source"} -> :ok
      _ -> {:error, :invalid_web_browsing_destination}
    end
  end

  # ── People access ─────────────────────────────────────────────────────

  @doc """
  Reads People access settings with one grouped query and no writes.
  Missing keys use embedded defaults; invalid persisted keys return
  `{:error, {:invalid_people_access_config, changeset}}`, never fallback values.
  """
  @spec get_people_access_config() ::
          {:ok, PeopleAccessConfig.t()}
          | {:error, {:invalid_people_access_config, Ecto.Changeset.t()}}
  def get_people_access_config do
    keys = Enum.map(PeopleAccessConfig.__schema__(:fields), &"people_access.#{&1}")

    attrs =
      from(c in Config, where: c.key in ^keys, select: {c.key, c.value})
      |> Repo.all()
      |> Map.new(fn {key, value} -> {String.replace_prefix(key, "people_access.", ""), value} end)

    case PeopleAccessConfig.changeset(%PeopleAccessConfig{}, attrs)
         |> Ecto.Changeset.apply_action(:validate) do
      {:ok, config} -> {:ok, config}
      {:error, changeset} -> {:error, {:invalid_people_access_config, changeset}}
    end
  end

  @doc """
  Authoritatively validates attributes and atomically saves all eight numeric keys.
  Partial attributes preserve current effective values. A corrupt group blocks
  partial saves; a complete valid payload can repair it. Unknown keys are ignored.
  Returns the typed saved config or a validation/persistence changeset (or the
  typed corrupt-read error). Concurrent complete saves use last-writer-wins semantics.
  """
  @spec save_people_access_config(term()) ::
          {:ok, PeopleAccessConfig.t()} | {:error, term()}
  def save_people_access_config(attrs) do
    changeset = PeopleAccessConfig.changeset(%PeopleAccessConfig{}, attrs)

    with {:ok, config} <- Ecto.Changeset.apply_action(changeset, :validate),
         {:ok, config} <- merge_people_access_config(config, changeset.params, attrs) do
      case Repo.transaction(people_access_config_multi(config)) do
        {:ok, _rows} -> {:ok, config}
        {:error, _field, reason, _changes} -> {:error, reason}
      end
    end
  end

  defp people_access_config_multi(config) do
    Enum.reduce(PeopleAccessConfig.__schema__(:fields), Ecto.Multi.new(), fn field, multi ->
      Ecto.Multi.run(multi, field, fn _repo, _changes ->
        set_config("people_access.#{field}", Map.fetch!(config, field))
      end)
    end)
  end

  defp merge_people_access_config(config, params, attrs) do
    if map_size(params) == length(PeopleAccessConfig.__schema__(:fields)) do
      {:ok, config}
    else
      with {:ok, current} <- get_people_access_config() do
        current |> PeopleAccessConfig.changeset(attrs) |> Ecto.Changeset.apply_action(:validate)
      end
    end
  end

  # ── Telemetry ─────────────────────────────────────────────────────────

  @doc "Loads telemetry collection settings from DB as `%TelemetryConfig{}`."
  def get_telemetry_config do
    keys = Enum.map(@telemetry_fields, &"telemetry.#{&1}")
    rows = Repo.all(from c in Config, where: c.key in ^keys)

    raw =
      Enum.reduce(rows, %{}, fn row, acc ->
        short = String.replace_prefix(row.key, "telemetry.", "")
        Map.put(acc, short, row.value)
      end)

    %TelemetryConfig{
      capture_infra_metrics: ParseUtils.parse_bool(raw["capture_infra_metrics"], false),
      request_duration_threshold_ms:
        ParseUtils.parse_int(raw["request_duration_threshold_ms"], 10),
      repo_query_duration_threshold_ms:
        ParseUtils.parse_int(raw["repo_query_duration_threshold_ms"], 5),
      no_answer_alert_threshold_percent:
        ParseUtils.parse_int(raw["no_answer_alert_threshold_percent"], 10),
      conversation_response_sla_ms:
        ParseUtils.parse_int(raw["conversation_response_sla_ms"], 1500)
    }
  end

  @doc "Persists telemetry settings from a validated `%TelemetryConfig{}` changeset."
  def save_telemetry_config(%Ecto.Changeset{valid?: true} = changeset) do
    config = Ecto.Changeset.apply_changes(changeset)

    Enum.each(@telemetry_fields, fn field ->
      value = Map.get(config, String.to_existing_atom(field))
      set_config("telemetry.#{field}", value)
    end)

    maybe_reload_telemetry_collector()

    {:ok, config}
  end

  def save_telemetry_config(%Ecto.Changeset{valid?: false} = changeset), do: {:error, changeset}

  # ── Outbound HTTP ─────────────────────────────────────────────────────

  @doc "Loads the global outbound HTTP security policy."
  def get_outbound_http_policy do
    fields = [@custom_authorization_schemes_field | @outbound_http_policy_fields]
    keys = Enum.map(fields, &"outbound_http.#{&1}")
    rows = Repo.all(from c in Config, where: c.key in ^keys)

    raw =
      Map.new(rows, fn row ->
        {String.replace_prefix(row.key, "outbound_http.", ""), row.value}
      end)

    %OutboundHttpPolicy{
      enabled: ParseUtils.parse_bool(raw["enabled"], false),
      block_loopback: ParseUtils.parse_bool(raw["block_loopback"], true),
      block_private_networks: ParseUtils.parse_bool(raw["block_private_networks"], true),
      block_link_local: ParseUtils.parse_bool(raw["block_link_local"], true),
      block_cloud_metadata: ParseUtils.parse_bool(raw["block_cloud_metadata"], true),
      block_carrier_grade_nat: ParseUtils.parse_bool(raw["block_carrier_grade_nat"], true),
      block_multicast: ParseUtils.parse_bool(raw["block_multicast"], true),
      block_unspecified: ParseUtils.parse_bool(raw["block_unspecified"], true),
      block_reserved: ParseUtils.parse_bool(raw["block_reserved"], true),
      block_ipv6_unique_local: ParseUtils.parse_bool(raw["block_ipv6_unique_local"], true),
      blacklisted_hosts: parse_string_list(raw["blacklisted_hosts"]),
      blacklisted_ips: parse_string_list(raw["blacklisted_ips"]),
      blacklisted_cidrs: parse_string_list(raw["blacklisted_cidrs"]),
      allowed_methods:
        parse_string_list(raw["allowed_methods"], OutboundHttpPolicy.safe_methods()),
      allowed_ports: parse_integer_list(raw["allowed_ports"]),
      custom_authorization_schemes:
        HttpAuthorizationSchemes.decode(raw[@custom_authorization_schemes_field]),
      max_timeout_ms: ParseUtils.parse_int(raw["max_timeout_ms"], 30_000),
      max_response_bytes: ParseUtils.parse_int(raw["max_response_bytes"], 100_000),
      follow_redirects: ParseUtils.parse_bool(raw["follow_redirects"], false)
    }
  end

  @doc "Persists a validated global outbound HTTP security policy."
  def save_outbound_http_policy(%Ecto.Changeset{valid?: true} = changeset) do
    policy = Ecto.Changeset.apply_changes(changeset)

    fields =
      if Map.has_key?(changeset.params || %{}, @custom_authorization_schemes_field),
        do: [@custom_authorization_schemes_field | @outbound_http_policy_fields],
        else: @outbound_http_policy_fields

    with {:ok, _} <- persist_config_fields(fields, "outbound_http", policy) do
      {:ok, get_outbound_http_policy()}
    end
  end

  def save_outbound_http_policy(%Ecto.Changeset{valid?: false} = changeset),
    do: {:error, changeset}

  @doc "Atomically replaces only the global outbound HTTP enabled flag."
  @spec replace_http_enabled(boolean()) :: {:ok, boolean()} | {:error, term()}
  def replace_http_enabled(enabled) when is_boolean(enabled) do
    changeset = OutboundHttpPolicy.changeset(%OutboundHttpPolicy{}, %{enabled: enabled})

    with {:ok, policy} <- Ecto.Changeset.apply_action(changeset, :update),
         {:ok, _} <- persist_config_fields(["enabled"], "outbound_http", policy) do
      {:ok, policy.enabled}
    end
  end

  def replace_http_enabled(_), do: {:error, :invalid_configuration}

  @doc "Atomically replaces only the global outbound HTTP method allowlist."
  @spec replace_http_allowed_methods([String.t()]) :: {:ok, [String.t()]} | {:error, term()}
  def replace_http_allowed_methods(methods) do
    changeset = OutboundHttpPolicy.allowed_methods_changeset(methods)

    with {:ok, policy} <- Ecto.Changeset.apply_action(changeset, :update),
         {:ok, _} <- persist_config_fields(["allowed_methods"], "outbound_http", policy) do
      {:ok, policy.allowed_methods}
    end
  end

  @doc "Atomically replaces only the global custom Authorization scheme allowlist."
  def replace_http_authorization_schemes(schemes) do
    changeset = OutboundHttpPolicy.scheme_changeset(schemes)

    with {:ok, policy} <- Ecto.Changeset.apply_action(changeset, :update),
         {:ok, _} <-
           persist_config_fields([@custom_authorization_schemes_field], "outbound_http", policy) do
      {:ok, policy.custom_authorization_schemes}
    end
  end

  # ── HTTP Credential Providers ────────────────────────────────────────

  @doc "Lists BO-managed dynamic HTTP credential providers."
  def list_http_credential_providers do
    HttpCredentialProvider
    |> order_by([provider], asc: provider.name)
    |> Repo.all()
  end

  @doc "Lists a bounded page of HTTP providers selected by trusted management options."
  def list_http_credential_providers(opts) do
    opts
    |> http_credential_providers()
    |> select([p], map(p, [:id, :name, :authorization_scheme, :host_patterns, :enabled]))
    |> Repo.all_by_id(opts)
  end

  @doc "Gets a BO-managed dynamic HTTP credential provider by id."
  def get_http_credential_provider(id, opts \\ []),
    do: Repo.get(http_credential_providers(opts), id)

  defp http_credential_providers(opts),
    do: where(HttpCredentialProvider, ^Keyword.get(opts, :filters, []))

  @doc "Gets a BO-managed dynamic HTTP credential provider by id, raising when absent."
  def get_http_credential_provider!(id), do: Repo.get!(HttpCredentialProvider, id)

  @doc "Returns a changeset for BO-managed dynamic HTTP credential providers."
  def change_http_credential_provider(%HttpCredentialProvider{} = provider, attrs \\ %{}) do
    HttpCredentialProvider.changeset(provider, attrs)
  end

  @doc "Creates a BO-managed dynamic HTTP credential provider."
  def create_http_credential_provider(attrs \\ %{}, opts \\ []) do
    %HttpCredentialProvider{access_scope: Keyword.get(opts, :access_scope, "shared")}
    |> change_http_credential_provider(attrs)
    |> validate_http_provider_scheme()
    |> Repo.insert()
  end

  @doc "Updates a BO-managed dynamic HTTP credential provider."
  def update_http_credential_provider(%HttpCredentialProvider{} = provider, attrs) do
    persist_http_credential_provider(provider, attrs, [])
  end

  @doc "Updates an HTTP provider selected by ID and trusted management options."
  def update_http_credential_provider(id, attrs, opts) do
    case get_http_credential_provider(id, opts) do
      nil -> {:error, :not_found}
      provider -> persist_http_credential_provider(provider, attrs, stale_error_field: :id)
    end
  end

  defp persist_http_credential_provider(provider, attrs, opts) do
    provider
    |> change_http_credential_provider(attrs)
    |> validate_http_provider_scheme()
    |> Repo.update(opts)
  end

  defp validate_http_provider_scheme(changeset) do
    scheme = Ecto.Changeset.get_field(changeset, :authorization_scheme)

    selecting_scheme? =
      Ecto.Changeset.changed?(changeset, :authorization_scheme) or
        Ecto.Changeset.get_field(changeset, :enabled) == true

    if changeset.valid? and is_binary(scheme) and selecting_scheme? and
         is_nil(
           HttpAuthorizationSchemes.resolve(
             get_outbound_http_policy().custom_authorization_schemes,
             scheme
           )
         ) do
      Ecto.Changeset.add_error(
        changeset,
        :authorization_scheme,
        "is not in the outbound HTTP allowlist"
      )
    else
      changeset
    end
  end

  @doc "Deletes a BO-managed dynamic HTTP credential provider."
  def delete_http_credential_provider(%HttpCredentialProvider{id: id}),
    do: delete_http_credential_provider(id, [])

  @doc "Deletes an unused provider selected by ID and trusted management options."
  def delete_http_credential_provider(id, opts) do
    query = http_credential_providers(opts)

    Repo.transaction(fn ->
      locked = Repo.one(from p in query, where: p.id == ^id, lock: "FOR UPDATE")

      case locked && delete_unused_http_provider(locked) do
        {:ok, deleted} -> deleted
        {:error, reason} -> Repo.rollback(reason)
        nil -> Repo.rollback(:not_found)
      end
    end)
  end

  defp delete_unused_http_provider(provider) do
    {:ok, provider_ref} = HttpCredentialProviderRef.format(provider.id)

    usage_count =
      Connect.Credential
      |> where([credential], credential.provider == ^provider_ref)
      |> Repo.aggregate(:count, :id)

    if usage_count == 0 do
      Repo.delete(provider)
    else
      changeset =
        provider
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(
          :id,
          "is referenced by #{usage_count} Auth Credential#{if usage_count == 1, do: "", else: "s"}"
        )

      {:error, changeset}
    end
  end

  # ── Model and retrieval settings ──────────────────────────────────────

  # One statement gives related keys the same database snapshot during saves.
  defp read_config_fields(namespace, fields) do
    keys = Enum.map(fields, &"#{namespace}.#{&1}")

    Repo.all(from c in Config, where: c.key in ^keys)
    |> Map.new(fn row -> {String.replace_prefix(row.key, namespace <> ".", ""), row.value} end)
  end

  @doc "Loads retrieval tuning without resolving legacy chat credentials."
  @spec get_retrieval_config() :: RetrievalConfig.t()
  def get_retrieval_config do
    raw =
      read_config_fields("llm", ~w(max_cosine_distance fusion_bm25_weight fusion_vector_weight))

    %RetrievalConfig{
      max_cosine_distance: ParseUtils.parse_float(raw["max_cosine_distance"], 0.45),
      fusion_bm25_weight: ParseUtils.parse_float(raw["fusion_bm25_weight"], 0.5),
      fusion_vector_weight: ParseUtils.parse_float(raw["fusion_vector_weight"], 0.5)
    }
  end

  @doc "Persists retrieval tuning without changing legacy model configuration."
  @spec save_retrieval_config(map()) :: {:ok, RetrievalConfig.t()} | {:error, Ecto.Changeset.t()}
  def save_retrieval_config(attrs) when is_map(attrs) do
    changeset = RetrievalConfig.changeset(get_retrieval_config(), attrs)

    if changeset.valid? do
      config = Ecto.Changeset.apply_changes(changeset)

      with {:ok, _} <-
             persist_config_fields(
               ~w(max_cosine_distance fusion_bm25_weight fusion_vector_weight),
               "llm",
               config
             ) do
        {:ok, get_retrieval_config()}
      end
    else
      {:error, changeset}
    end
  end

  @doc "Loads the RAG reranking selection; legacy decision calls delegate to the global owner."
  def get_rag_model_config(:decision), do: get_decision_model_config()
  def get_rag_model_config(:reranking), do: get_specialized_model_config(:reranking)

  defp get_specialized_model_config(kind) do
    raw = read_config_fields(specialized_model_prefix(kind), ~w(credential_id model))

    %OperationModelConfig{
      credential_id: ParseUtils.parse_int(raw["credential_id"], nil),
      model: blank_to_nil(raw["model"])
    }
  end

  @doc "Whether a dedicated model selection has been saved, including an explicit empty selection."
  @spec model_config_initialized?(:translation | :small | :reranking | :decision | :transcription) ::
          boolean()
  def model_config_initialized?(kind) when kind in [:translation, :small] do
    map_size(
      read_config_fields(operation_model_prefix(kind), ~w(credential_id model temperature top_p))
    ) > 0
  end

  def model_config_initialized?(kind) when kind in [:reranking, :decision, :transcription] do
    map_size(read_config_fields(specialized_model_prefix(kind), ~w(credential_id model))) > 0
  end

  @doc "Saves RAG reranking; legacy decision calls delegate to the global owner."
  def save_rag_model_config(:decision, attrs), do: save_decision_model_config(attrs)

  def save_rag_model_config(:reranking, attrs),
    do: save_specialized_model_config(:reranking, attrs)

  defp save_specialized_model_config(kind, attrs) when is_map(attrs) do
    changeset = OperationModelConfig.changeset(get_specialized_model_config(kind), attrs, kind)

    # A custom endpoint cannot validate a model inherited from another credential.
    # Require the caller to explicitly select its model when changing credentials.
    allow_custom? =
      kind != :transcription and
        (not Map.has_key?(changeset.changes, :credential_id) or
           Map.has_key?(attrs, :model) or Map.has_key?(attrs, "model"))

    supports? =
      if kind == :transcription,
        do: &ProviderSpec.transcription_model_supported?/1,
        else: &OperationModelConfig.supports?(&1, kind)

    changeset =
      validate_model_selection(
        changeset,
        supports?,
        allow_custom?
      )

    if changeset.valid? do
      config = Ecto.Changeset.apply_changes(changeset)

      with {:ok, _} <-
             persist_config_fields(
               ~w(credential_id model),
               specialized_model_prefix(kind),
               config
             ) do
        {:ok, get_specialized_model_config(kind)}
      end
    else
      {:error, changeset}
    end
  end

  @doc "Returns the global decision credential/model pair in one snapshot."
  @spec get_decision_model_config() :: OperationModelConfig.t()
  def get_decision_model_config, do: get_specialized_model_config(:decision)

  @doc "Validates and atomically saves the global decision selection."
  @spec save_decision_model_config(map()) ::
          {:ok, OperationModelConfig.t()} | {:error, Ecto.Changeset.t()}
  def save_decision_model_config(attrs), do: save_specialized_model_config(:decision, attrs)

  @doc "Returns the global transcription credential/model pair without resolving secrets."
  @spec get_transcription_model_config() :: OperationModelConfig.t()
  def get_transcription_model_config, do: get_specialized_model_config(:transcription)

  @doc "Validates and atomically saves the global transcription selection."
  @spec save_transcription_model_config(map()) ::
          {:ok, OperationModelConfig.t()} | {:error, Ecto.Changeset.t()}
  def save_transcription_model_config(attrs),
    do: save_specialized_model_config(:transcription, attrs)

  defp specialized_model_prefix(:decision), do: "global.decision_model"
  defp specialized_model_prefix(:reranking), do: "rag.reranking"
  defp specialized_model_prefix(:transcription), do: "global.transcription"

  @doc "Loads an independent translation or small-model selection, without resolving secrets."
  def get_operation_model_config(kind) when kind in [:translation, :small] do
    raw =
      read_config_fields(operation_model_prefix(kind), ~w(credential_id model temperature top_p))

    %OperationModelConfig{
      credential_id: ParseUtils.parse_int(raw["credential_id"], nil),
      model: blank_to_nil(raw["model"]),
      temperature: ParseUtils.parse_float(raw["temperature"], 0.0),
      top_p: ParseUtils.parse_float(raw["top_p"], 0.9)
    }
  end

  @doc "Atomically saves a dedicated operation selection and sampling."
  def save_operation_model_config(kind, attrs) when kind in [:translation, :small] do
    changeset =
      get_operation_model_config(kind)
      |> OperationModelConfig.changeset(attrs)
      |> validate_model_selection(&OperationModelConfig.supports?/1, true)

    if changeset.valid? do
      config = Ecto.Changeset.apply_changes(changeset)

      with {:ok, _} <-
             persist_config_fields(
               ~w(credential_id model temperature top_p),
               operation_model_prefix(kind),
               config
             ) do
        {:ok, get_operation_model_config(kind)}
      end
    else
      {:error, changeset}
    end
  end

  defp validate_model_selection(%{valid?: false} = changeset, _supports?, _allow_custom?),
    do: changeset

  defp validate_model_selection(changeset, supports?, allow_custom?) do
    id = Ecto.Changeset.get_field(changeset, :credential_id)
    model = Ecto.Changeset.get_field(changeset, :model)

    case {id, id && get_ai_provider_credential(id)} do
      {nil, _} ->
        changeset

      {_, nil} ->
        Ecto.Changeset.add_error(changeset, :credential_id, "does not exist")

      {_, credential} ->
        validate_catalog_model(changeset, credential, model, supports?, allow_custom?)
    end
  end

  defp validate_catalog_model(changeset, credential, model, supports?, allow_custom?) do
    models = ProviderModels.models_for_credential(credential)

    if (allow_custom? and models == []) or
         Enum.any?(models, &(&1.id == model and supports?.(&1))) do
      changeset
    else
      Ecto.Changeset.add_error(changeset, :model, "is not a compatible model for this provider")
    end
  end

  defp operation_model_prefix(:translation), do: "rag.translation"
  defp operation_model_prefix(:small), do: "global.small_model"

  # ── Embedding ─────────────────────────────────────────────────────────

  @doc "Loads Embedding configuration from DB as `%EmbeddingConfig{}`."
  def get_embedding_config do
    keys = Enum.map(@embedding_read_fields, &"embedding.#{&1}")
    rows = Repo.all(from c in Config, where: c.key in ^keys)

    raw =
      Map.new(rows, fn row -> {String.replace_prefix(row.key, "embedding.", ""), row.value} end)

    build_embedding_config(raw)
  end

  defp build_embedding_config(raw) do
    config =
      %EmbeddingConfig{
        credential_id: ParseUtils.parse_int(raw["credential_id"], nil),
        provider: "custom",
        endpoint: "http://localhost:11434/v1",
        api_key: "",
        model: raw["model"] || "bge-multilingual-gemma2",
        dimension: ParseUtils.parse_int(raw["dimension"], 3584),
        chunk_min_tokens: ParseUtils.parse_int(raw["chunk_min_tokens"], 400),
        chunk_max_tokens: ParseUtils.parse_int(raw["chunk_max_tokens"], 900)
      }

    merge_connection_fields_from_credential(config)
  end

  @doc "Returns true when the chunks table exists in the database."
  def embedding_ready?, do: Chunk.table_exists?()

  @doc "Persists Embedding settings from a validated `%EmbeddingConfig{}` changeset."
  def save_embedding_config(%Ecto.Changeset{valid?: true} = changeset) do
    new_config = Ecto.Changeset.apply_changes(changeset)
    saved_model = get_config("embedding.model")

    multi = build_embedding_multi(new_config, saved_model)

    case Repo.transaction(multi) do
      {:ok, _} -> {:ok, get_embedding_config()}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  def save_embedding_config(%Ecto.Changeset{valid?: false} = changeset), do: {:error, changeset}

  # ── Image to Text ──────────────────────────────────────────────────────

  @doc "Loads Image-to-Text configuration from DB as `%ImageToTextConfig{}`."
  def get_image_to_text_config do
    keys = Enum.map(@image_to_text_read_fields, &"image_to_text.#{&1}")
    rows = Repo.all(from c in Config, where: c.key in ^keys)

    raw =
      Map.new(rows, fn row ->
        {String.replace_prefix(row.key, "image_to_text.", ""), row.value}
      end)

    config =
      %ImageToTextConfig{
        credential_id: ParseUtils.parse_int(raw["credential_id"], nil),
        provider: "custom",
        endpoint: "http://localhost:11434/v1",
        api_key: "",
        model: raw["model"] || "pixtral-12b-2409"
      }

    merge_connection_fields_from_credential(config)
  end

  @doc "Persists Image-to-Text settings from a validated `%ImageToTextConfig{}` changeset."
  def save_image_to_text_config(%Ecto.Changeset{valid?: true} = changeset) do
    config = Ecto.Changeset.apply_changes(changeset)
    persist_config_values(@image_to_text_write_fields, "image_to_text", config)
    {:ok, get_image_to_text_config()}
  end

  def save_image_to_text_config(%Ecto.Changeset{valid?: false} = changeset),
    do: {:error, changeset}

  # ── AI Provider Credentials ────────────────────────────────────────────

  @doc "Lists all AI provider credentials."
  def list_ai_provider_credentials do
    AIProviderCredential
    |> order_by([c], asc: c.name)
    |> Repo.all()
    |> project_ai_auth_kinds()
  end

  @doc "Lists canonical credential IDs exposed by AI provider configurations."
  def list_ai_provider_connect_credential_ids do
    credentials =
      AIProviderCredential
      |> select([credential], {
        credential.connect_credential_id,
        credential.metadata
      })
      |> Repo.all()

    {pending, available} =
      Enum.reduce(credentials, {[], []}, fn {id, metadata}, {pending, available} ->
        if MapUtils.metadata_value(metadata || %{}, "oauth_setup_pending") == true,
          do: {[id | pending], available},
          else: {pending, [id | available]}
      end)

    completed_pending =
      Grant
      |> where(
        [grant],
        grant.credential_id in ^pending and grant.resource_type == "connect_credential" and
          grant.owner_type == "org" and is_nil(grant.owner_id) and grant.status == "active"
      )
      |> select([grant], grant.credential_id)
      |> Repo.all()

    available ++ completed_pending
  end

  @doc "Gets an AI provider credential by id, raising if not found."
  def get_ai_provider_credential!(id),
    do: id |> then(&Repo.get!(AIProviderCredential, &1)) |> project_ai_auth_kind()

  @doc "Gets an AI provider credential by id, returning `nil` when not found."
  def get_ai_provider_credential(id),
    do: id |> then(&Repo.get(AIProviderCredential, &1)) |> project_ai_auth_kind()

  @doc "Gets an AI provider credential by name, returning `nil` when not found."
  def get_ai_provider_credential_by_name(name) when is_binary(name) do
    AIProviderCredential |> Repo.get_by(name: name) |> project_ai_auth_kind()
  end

  defp project_ai_auth_kind(nil), do: nil

  defp project_ai_auth_kind(%AIProviderCredential{} = credential) do
    [credential] |> project_ai_auth_kinds() |> hd()
  end

  defp project_ai_auth_kinds(credentials) do
    ids = Enum.map(credentials, & &1.connect_credential_id)

    kinds =
      Credential
      |> where([c], c.id in ^ids)
      |> select([c], {c.id, c.auth_kind})
      |> Repo.all()
      |> Map.new()

    Enum.map(credentials, &%{&1 | auth_kind: Map.get(kinds, &1.connect_credential_id)})
  end

  @doc "Resolves canonical global runtime authentication through Engine's confidential boundary."
  @spec resolve_ai_provider_authentication(AIProviderCredential.t() | nil, keyword()) ::
          {:ok, Zaq.Engine.Connect.ResolvedCredential.t()} | {:error, term()}
  def resolve_ai_provider_authentication(credential, opts \\ [])

  def resolve_ai_provider_authentication(%AIProviderCredential{id: id}, opts)
      when is_integer(id) do
    event =
      Event.new(%{credential_id: id}, :engine,
        actor: %{kind: :system, subject: "system-ai-runtime"},
        opts: [action: :resolve_ai_runtime_credential, confidential: true]
      )

    node_router = Keyword.get(opts, :node_router_module, NodeRouter)

    case node_router.dispatch(event).response do
      {:ok, %{resolved_credential: resolved}} -> {:ok, resolved}
      {:ok, nil} -> {:error, %{credential_id: nil, reason: :credential_unavailable}}
      {:error, _} = error -> error
      other -> {:error, {:invalid_runtime_credential_response, other}}
    end
  end

  def resolve_ai_provider_authentication(_, _opts),
    do: {:error, %{credential_id: nil, reason: :credential_unavailable}}

  @doc "Returns the canonical Connect API key/access token, or blank for no-auth/unavailable."
  @spec resolve_ai_provider_api_key(AIProviderCredential.t() | nil) :: String.t()
  def resolve_ai_provider_api_key(nil), do: ""

  def resolve_ai_provider_api_key(%AIProviderCredential{} = credential) do
    case resolve_ai_provider_authentication(credential) do
      {:ok, %{authentication: %{api_key: key}}} -> key
      {:ok, %{authentication: %{access_token: token}}} -> token
      {:ok, %{auth_kind: "none", authentication: %{}}} -> ""
      {:error, _} -> ""
    end
  end

  @doc "Returns a changeset for AI provider credentials."
  def change_ai_provider_credential(%AIProviderCredential{} = credential, attrs \\ %{}) do
    credential
    |> with_personal_credential_policy()
    |> AIProviderCredential.changeset(attrs)
  end

  defp with_personal_credential_policy(
         %AIProviderCredential{connect_credential_id: id} = credential
       )
       when is_integer(id) do
    case Connect.fetch_credential(id) do
      {:ok, %{personal_credential_policy: policy}} ->
        %{credential | personal_credential_policy: policy}

      _ ->
        credential
    end
  end

  defp with_personal_credential_policy(credential), do: credential

  @doc "Creates an AI provider credential."
  def create_ai_provider_credential(attrs \\ %{}) do
    attrs = strip_ai_auth_metadata(attrs)
    initial = AIProviderCredential.changeset(%AIProviderCredential{}, attrs)

    if initial.valid? or errors_only_for_connection?(initial) do
      Repo.transaction(fn -> create_ai_provider_credential_transaction(attrs) end)
      |> project_ai_auth_result()
    else
      {:error, initial}
    end
  end

  @doc "Updates an AI provider credential."
  def update_ai_provider_credential(%AIProviderCredential{} = credential, attrs) do
    attrs = attrs |> strip_ai_auth_metadata() |> maybe_drop_blank_api_key()
    initial = AIProviderCredential.changeset(credential, attrs)

    if initial.valid? do
      Repo.transaction(fn -> update_ai_provider_credential_transaction(credential.id, attrs) end)
      |> project_ai_auth_result()
    else
      {:error, initial}
    end
  end

  @doc "Deletes an AI provider credential unless referenced by system configs."
  def delete_ai_provider_credential(%AIProviderCredential{} = credential) do
    case credential_usage_keys(credential.id) do
      [] ->
        Repo.transaction(fn -> delete_ai_provider_credential_transaction(credential.id) end)

      _in_use_keys ->
        {:error,
         Ecto.Changeset.add_error(
           Ecto.Changeset.change(credential),
           :base,
           "cannot delete credential currently used by system configuration"
         )}
    end
  end

  defp create_ai_provider_credential_transaction(attrs) do
    with {:ok, connect_id} <- AIProviderCredentialConfiguration.save(nil, attrs),
         {:ok, credential} <-
           attrs
           |> Map.put(connection_key(attrs), connect_id)
           |> then(&AIProviderCredential.changeset(%AIProviderCredential{}, &1))
           |> save_ai_provider_credential(:insert) do
      credential
    else
      {:error, %Ecto.Changeset{} = changeset} -> Repo.rollback(changeset)
      {:error, reason} -> Repo.rollback(ai_credential_error(attrs, reason))
    end
  end

  defp update_ai_provider_credential_transaction(id, attrs) do
    current = lock_ai_provider_credential(id)

    with {:ok, updated} <-
           current
           |> AIProviderCredential.changeset(attrs)
           |> save_ai_provider_credential(:update),
         {:ok, _connect_id} <- AIProviderCredentialConfiguration.save(updated, attrs) do
      updated
    else
      {:error, %Ecto.Changeset{} = changeset} -> Repo.rollback(changeset)
      {:error, reason} -> Repo.rollback(ai_credential_error(attrs, reason))
    end
  end

  defp project_ai_auth_result({:ok, credential}), do: {:ok, project_ai_auth_kind(credential)}
  defp project_ai_auth_result(error), do: error

  defp delete_ai_provider_credential_transaction(id) do
    current = lock_ai_provider_credential(id)
    connect_credential = Connect.get_credential!(current.connect_credential_id)
    deleted = Repo.delete!(current)

    case Connect.delete_credential(connect_credential) do
      {:ok, _} -> deleted
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp lock_ai_provider_credential(id) do
    Repo.one!(from c in AIProviderCredential, where: c.id == ^id, lock: "FOR UPDATE")
  end

  defp save_ai_provider_credential(%Ecto.Changeset{} = changeset, operation) do
    case encrypt_secret_field(changeset, :api_key, Ecto.Changeset.get_change(changeset, :api_key)) do
      {:ok, :skip} ->
        persist_ai_provider_credential(changeset, operation)

      {:ok, encrypted_api_key} ->
        changeset
        |> Ecto.Changeset.put_change(:api_key, encrypted_api_key)
        |> persist_ai_provider_credential(operation)

      {:error, %Ecto.Changeset{} = failed_changeset} ->
        {:error, failed_changeset}
    end
  end

  defp persist_ai_provider_credential(changeset, :insert), do: Repo.insert(changeset)
  defp persist_ai_provider_credential(changeset, :update), do: Repo.update(changeset)

  defp connection_key(attrs) do
    if attrs != %{} and Enum.all?(Map.keys(attrs), &is_binary/1),
      do: "connect_credential_id",
      else: :connect_credential_id
  end

  defp ai_credential_error(attrs, reason) do
    changeset =
      attrs
      |> Map.put(connection_key(attrs), 0)
      |> then(&AIProviderCredential.changeset(%AIProviderCredential{}, &1))

    case reason do
      :encryption_failed ->
        case encrypt_secret_field(
               changeset,
               :api_key,
               Ecto.Changeset.get_change(changeset, :api_key)
             ) do
          {:error, failed} -> failed
          _ -> Ecto.Changeset.add_error(changeset, :api_key, "could not be encrypted")
        end

      :global_grant_unusable ->
        if Map.get(attrs, :auth_kind, Map.get(attrs, "auth_kind")) == "api_key" do
          Ecto.Changeset.add_error(
            changeset,
            :api_key,
            "enter an API key or choose No authentication"
          )
        else
          Ecto.Changeset.add_error(
            changeset,
            :base,
            "a usable global credential is required for disabled or optional personal credentials"
          )
        end

      _ ->
        Ecto.Changeset.add_error(
          changeset,
          :base,
          "authentication configuration is invalid",
          reason: reason
        )
    end
  end

  defp errors_only_for_connection?(%Ecto.Changeset{errors: errors}),
    do: Enum.all?(errors, fn {field, _} -> field == :connect_credential_id end)

  defp maybe_drop_blank_api_key(attrs) when is_map(attrs) do
    attrs
    |> Map.drop(blank_api_key_attr_keys(attrs))
  end

  defp strip_ai_auth_metadata(attrs) when is_map(attrs) do
    Enum.reduce([:metadata, "metadata"], attrs, fn key, acc ->
      case Map.fetch(acc, key) do
        {:ok, metadata} when is_map(metadata) ->
          Map.put(acc, key, Map.drop(metadata, ["auth_kind", :auth_kind]))

        _ ->
          acc
      end
    end)
  end

  defp strip_ai_auth_metadata(attrs), do: attrs

  defp blank_api_key_attr_keys(attrs) do
    []
    |> maybe_add_blank_key(attrs, :api_key)
    |> maybe_add_blank_key(attrs, "api_key")
  end

  defp maybe_add_blank_key(keys, attrs, key) do
    if Map.get(attrs, key) == "" do
      [key | keys]
    else
      keys
    end
  end

  defp merge_connection_fields_from_credential(%{credential_id: nil} = config), do: config

  defp merge_connection_fields_from_credential(config) do
    case Repo.get(AIProviderCredential, config.credential_id) do
      %AIProviderCredential{} = credential ->
        %{
          config
          | provider: credential.provider,
            endpoint: credential.endpoint,
            api_key: resolve_ai_provider_api_key(credential)
        }

      _ ->
        config
    end
  end

  defp credential_usage_keys(id) do
    id_value = to_string(id)

    [
      "embedding.credential_id",
      "image_to_text.credential_id",
      "rag.reranking.credential_id",
      "rag.translation.credential_id",
      "global.small_model.credential_id",
      "global.decision_model.credential_id",
      "global.transcription.credential_id"
    ]
    |> Enum.filter(fn key -> get_config(key) == id_value end)
  end

  defp persist_embedding_field(field, value), do: set_config("embedding.#{field}", value)

  defp persist_config_values(fields, namespace, config) do
    Enum.each(fields, fn field ->
      value = encrypted_field_value(field, config)
      set_config("#{namespace}.#{field}", value)
    end)
  end

  defp persist_config_fields(fields, namespace, config) do
    Repo.transaction(fn ->
      Enum.each(fields, fn field ->
        persist_config_field(field, namespace, config)
      end)
    end)
  end

  defp persist_config_field(field, namespace, config) do
    case set_config("#{namespace}.#{field}", encrypted_field_value(field, config)) do
      {:ok, _} -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp encrypted_field_value(field, config)
       when field in [
              "blacklisted_hosts",
              "blacklisted_ips",
              "blacklisted_cidrs",
              "allowed_methods",
              "allowed_ports",
              @custom_authorization_schemes_field
            ] do
    config
    |> Map.get(String.to_existing_atom(field))
    |> Jason.encode!()
  end

  defp encrypted_field_value(field, config),
    do: Map.get(config, String.to_existing_atom(field))

  defp parse_string_list(nil), do: []
  defp parse_string_list(""), do: []
  defp parse_string_list(value), do: parse_string_list(value, [])

  defp parse_string_list(nil, default), do: default
  defp parse_string_list("", default), do: default

  defp parse_string_list(value, default) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, values} when is_list(values) -> Enum.map(values, &to_string/1)
      _ -> default
    end
  end

  defp parse_integer_list(nil), do: []
  defp parse_integer_list(""), do: []

  defp parse_integer_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, values} when is_list(values) ->
        values
        |> Enum.map(fn
          value when is_integer(value) -> value
          value -> ParseUtils.parse_int(value, nil)
        end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp build_embedding_multi(new_config, saved_model) do
    @embedding_write_fields
    |> Enum.reduce(Ecto.Multi.new(), fn field, multi ->
      value = encrypted_field_value(field, new_config)

      Ecto.Multi.run(multi, {:config, field}, fn _repo, _changes ->
        persist_embedding_field(field, value)
      end)
    end)
    |> Ecto.Multi.run(:table_op, fn _repo, _changes ->
      embedding_table_op(new_config, saved_model)
    end)
  end

  defp embedding_table_op(new_config, saved_model) do
    cond do
      not Chunk.table_exists?() ->
        {:ok, Chunk.create_table(new_config.dimension)}

      saved_model != nil and saved_model != new_config.model ->
        {:ok, Chunk.reset_table(new_config.dimension)}

      true ->
        {:ok, :noop}
    end
  end

  defp encrypt_secret_field(_changeset, _field, value) when value in [nil, ""],
    do: {:ok, :skip}

  defp encrypt_secret_field(changeset, field, value) when is_binary(value) do
    if EncryptedString.encrypted?(value) do
      {:ok, value}
    else
      case EncryptedString.encrypt(value) do
        {:ok, encrypted} -> {:ok, encrypted}
        {:error, reason} -> {:error, secret_encryption_error(changeset, field, reason)}
      end
    end
  end

  defp secret_encryption_error(changeset, field, :missing_encryption_key) do
    Ecto.Changeset.add_error(
      Ecto.Changeset.delete_change(changeset, field),
      field,
      "could not be encrypted: missing SYSTEM_CONFIG_ENCRYPTION_KEY"
    )
  end

  defp secret_encryption_error(changeset, field, :invalid_encryption_key) do
    Ecto.Changeset.add_error(
      Ecto.Changeset.delete_change(changeset, field),
      field,
      "could not be encrypted: invalid SYSTEM_CONFIG_ENCRYPTION_KEY"
    )
  end

  defp secret_encryption_error(changeset, field, _reason) do
    changeset
    |> Ecto.Changeset.delete_change(field)
    |> Ecto.Changeset.add_error(field, "could not be encrypted")
  end

  defp maybe_reload_telemetry_collector do
    if Process.whereis(Collector) do
      Collector.reload_policy()
    end

    :ok
  end
end
