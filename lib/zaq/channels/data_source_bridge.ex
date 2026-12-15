defmodule Zaq.Channels.DataSourceBridge do
  @moduledoc """
  DataSource-domain bridge routing and delegation helpers.

  This module is the Channels boundary for DataSource operations (auth,
  resource listing/download, listener setup/teardown, provider watch setup and
  teardown, and webhook handling). It resolves provider bridge modules via
  `Zaq.Channels.Bridge` and delegates transport-specific behavior to the
  concrete bridge implementation.

  Provider watch callbacks are intentionally provider-facing. Durable watch
  channel runtime state and checkpoints are stored by `Zaq.Engine.DataSources`,
  while watched-record filtering and document deletion are owned by
  `Zaq.Ingestion`.

  ## Adding a new Data Source provider

  There are two supported paths:

  1. Add a connector to an existing DataSource implementation bridge.
     - Current implementation bridges:
       - `Zaq.Channels.JidoConnectBridge`
     - Wire or enable the provider connector in that bridge's underlying
       integration stack.
     - Check the selected bridge moduledoc for provider-specific onboarding
       details and required follow-up steps.

  2. Add a new DataSource implementation bridge.
     - Define a bridge module under `lib/zaq/channels/`.
     - `@behaviour Zaq.Channels.Bridge`
     - `@behaviour Zaq.Channels.DataSourceBridge`
     - `use Zaq.Channels.Bridge`
     - Implement the callbacks declared in this module according to provider
       capabilities (return `{:error, :unsupported}` for unsupported actions).
     - Ensure provider resolution and runtime sync paths remain routed through
       `Zaq.Channels.Bridge`.

  File operations receive a normalized `Zaq.Events.TrustedContext` as their third callback
  argument. Identity and explicit permission bypass therefore remain separate from provider
  parameters and cannot be supplied by model-controlled request fields. Bridge callback params
  contain only provider business fields such as `file_id`, `config_id`, metadata, and content;
  they never carry the full `%Zaq.Contracts.Record{}`.

  Mutations through a signed Record are authorized here before the bridge callback runs.
  Provider-based `update_file/3` is available only to bridges that implement
  `owns_permission_checks?/0`, because those bridges re-check permissions in their source
  system. Other bridges must mutate via signed Records so this boundary can enforce the
  Record permissions.
  """

  alias Zaq.Channels.Bridge
  alias Zaq.Channels.ProviderCatalog
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Authorization
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Contracts.RecordPage
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Events.Helper
  alias Zaq.Events.TrustedContext
  alias Zaq.Utils.Map, as: MapUtils

  @callback auth_handshake(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback list_resources(map(), map()) :: {:ok, RecordPage.t()} | {:error, term()}
  @callback download_resource(map(), map(), map()) :: {:ok, term()} | {:error, term()}
  @callback setup_listener(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback teardown_listener(map(), map()) :: :ok | {:error, term()}
  @callback watch_changes(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback unwatch_changes(map(), map()) :: :ok | {:error, term()}
  @callback watch_item(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback unwatch_item(map(), map()) :: :ok | {:ok, term()} | {:error, term()}
  @callback handle_webhook(map(), map()) :: {:ok, term()} | {:error, term()}
  @callback oauth_authorize_url(map(), map()) :: {:ok, String.t()} | {:error, term()}
  @callback oauth_exchange_code(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback oauth_refresh_token(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback oauth_default_scopes(map()) :: {:ok, [String.t()]} | {:error, term()}
  @callback oauth_token_endpoint(map()) :: {:ok, String.t()} | {:error, term()}
  @callback list_source_scopes(map(), map()) :: {:ok, [map()]} | {:error, term()}
  @callback resolve_folder(map(), String.t(), TrustedContext.t()) ::
              {:ok, String.t()} | {:error, term()}
  @callback list_files(map(), map(), TrustedContext.t()) ::
              {:ok, RecordPage.t()} | {:error, term()}
  @callback create_file(map(), map(), TrustedContext.t()) :: {:ok, map()} | {:error, term()}
  @callback get_file(map(), map(), TrustedContext.t()) :: {:ok, map()} | {:error, term()}
  @callback update_file(map(), map(), TrustedContext.t()) :: {:ok, map()} | {:error, term()}
  @callback delete_file(map(), map(), TrustedContext.t()) :: {:ok, map()} | {:error, term()}
  @callback search_files(map(), map(), TrustedContext.t()) ::
              {:ok, RecordPage.t()} | {:error, term()}
  @doc """
  Downloads content. When `required_record_fields` is present, a bridge may
  return a separate `source_record` and `acquired_record_fields`. The latter
  names fields already looked up, even if unavailable, so they are not fetched twice.
  """
  @callback download_document(map(), map(), TrustedContext.t()) ::
              {:ok, map()} | {:error, term()}
  @doc """
  Lists source permissions. Set `metadata.incomplete_permission_projection?` when
  the provider omits permissions or the bridge drops malformed entries. Such a
  page remains useful for listing but cannot supply a signed source snapshot.
  """
  @callback list_permissions(map(), map(), TrustedContext.t()) ::
              {:ok, RecordPage.t()} | {:error, term()}
  @callback replace_permissions(map(), map(), TrustedContext.t()) ::
              {:ok, map()} | {:error, term()}
  @callback update_permissions(map(), map(), TrustedContext.t()) ::
              {:ok, map()} | {:error, term()}
  @callback channel_stats(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback export_options(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_inspect(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_get(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_create(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_add_tab(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_update_values(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_append_values(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_clear_values(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback sheet_delete_tab(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback owns_permission_checks?() :: boolean()

  # Every callback above is optional. This module already dispatches through
  # `supports_callback?/3` and answers `{:error, :unsupported}` for anything a bridge does
  # not export, so partial implementation is the design, not an accident — a provider that
  # has no spreadsheets should not have to stub twelve sheet functions. Declaring them
  # optional makes the behaviour say what the dispatcher already does, and lets a narrow
  # bridge (`Zaq.Channels.DiskBridge`) still get compile-time checking on the callbacks it
  # does implement.
  @optional_callbacks auth_handshake: 2,
                      list_resources: 2,
                      download_resource: 3,
                      setup_listener: 2,
                      teardown_listener: 2,
                      watch_changes: 2,
                      unwatch_changes: 2,
                      watch_item: 2,
                      unwatch_item: 2,
                      handle_webhook: 2,
                      oauth_authorize_url: 2,
                      oauth_exchange_code: 2,
                      oauth_refresh_token: 2,
                      oauth_default_scopes: 1,
                      oauth_token_endpoint: 1,
                      list_source_scopes: 2,
                      resolve_folder: 3,
                      list_files: 3,
                      create_file: 3,
                      get_file: 3,
                      update_file: 3,
                      delete_file: 3,
                      search_files: 3,
                      download_document: 3,
                      list_permissions: 3,
                      replace_permissions: 3,
                      update_permissions: 3,
                      channel_stats: 2,
                      export_options: 2,
                      sheet_inspect: 2,
                      sheet_get: 2,
                      sheet_create: 2,
                      sheet_add_tab: 2,
                      sheet_update_values: 2,
                      sheet_append_values: 2,
                      sheet_clear_values: 2,
                      sheet_delete_tab: 2,
                      owns_permission_checks?: 0

  @required_capabilities [
    :list_items,
    :count_items,
    :list_principals,
    :count_principals,
    :get_item_metadata,
    :list_item_versions,
    :download_items,
    :create_item,
    :update_item,
    :delete_item,
    :manage_item_permissions,
    :search_items,
    :sheet_inspect,
    :sheet_get,
    :sheet_create,
    :sheet_add_tab,
    :sheet_update_values,
    :sheet_append_values,
    :sheet_clear_values,
    :sheet_delete_tab,
    :watch_changes_webhook,
    :receive_change_webhook
  ]

  @capability_meta %{
    list_items: "List files and folders",
    count_items: "Count files and folders",
    list_principals: "List users/principals with access",
    count_principals: "Count users/principals with access",
    get_item_metadata: "Get file/folder metadata",
    list_item_versions: "Get file/folder versions",
    download_items: "Download file/folder selection",
    create_item: "Add file",
    update_item: "Edit file",
    delete_item: "Delete a file/folder",
    manage_item_permissions: "Manage file/folder permissions",
    search_items: "Search for a file",
    sheet_inspect: "Inspect spreadsheet metadata",
    sheet_get: "Read sheet values or spreadsheet metadata",
    sheet_create: "Create a spreadsheet",
    sheet_add_tab: "Add a tab in a spreadsheet",
    sheet_update_values: "Update a sheet range",
    sheet_append_values: "Append rows to a sheet",
    sheet_clear_values: "Clear a sheet range",
    sheet_delete_tab: "Delete a tab in a spreadsheet",
    watch_changes_webhook: "Register webhook watch for change notifications",
    receive_change_webhook: "Verify and normalize webhook change payloads"
  }

  @doc "Runs provider auth handshake through the configured DataSource bridge."
  @spec auth_handshake(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def auth_handshake(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :auth_handshake, 2) || {:error, :unsupported} do
      bridge.auth_handshake(config, params)
    end
  end

  @doc "Lists provider resources through the configured DataSource bridge."
  @spec list_resources(atom() | String.t(), map()) :: {:ok, RecordPage.t()} | {:error, term()}
  def list_resources(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :list_resources, 2) || {:error, :unsupported} do
      bridge.list_resources(config, params)
      |> seal_response(config)
    end
  end

  @doc "Downloads a provider resource through the configured DataSource bridge."
  @spec download_resource(atom() | String.t(), map(), map()) :: {:ok, term()} | {:error, term()}
  def download_resource(provider, resource, params \\ %{})
      when is_map(resource) and is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :download_resource, 3) || {:error, :unsupported} do
      bridge.download_resource(config, resource, params)
    end
  end

  @doc "Sets up a provider listener through the configured DataSource bridge."
  @spec setup_listener(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def setup_listener(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :setup_listener, 2) || {:error, :unsupported} do
      bridge.setup_listener(config, params)
    end
  end

  @doc "Tears down a provider listener through the configured DataSource bridge."
  @spec teardown_listener(atom() | String.t(), map()) :: :ok | {:error, term()}
  def teardown_listener(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :teardown_listener, 2) || {:error, :unsupported} do
      bridge.teardown_listener(config, params)
    end
  end

  @doc "Starts provider change watch through the configured DataSource bridge."
  @spec watch_changes(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def watch_changes(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :watch_changes, 2) || {:error, :unsupported} do
      bridge.watch_changes(config, params)
    end
  end

  @doc "Stops provider change watch through the configured DataSource bridge."
  @spec unwatch_changes(atom() | String.t(), map()) :: :ok | {:error, term()}
  def unwatch_changes(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :unwatch_changes, 2) || {:error, :unsupported} do
      bridge.unwatch_changes(config, params)
    end
  end

  @doc "Starts provider watch registration for a specific data-source item."
  @spec watch_item(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def watch_item(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :watch_item, 2) || {:error, :unsupported} do
      bridge.watch_item(config, params)
    end
  end

  @doc "Stops provider watch registration for a specific data-source item."
  @spec unwatch_item(atom() | String.t(), map()) :: :ok | {:ok, term()} | {:error, term()}
  def unwatch_item(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :unwatch_item, 2) || {:error, :unsupported} do
      bridge.unwatch_item(config, params)
    end
  end

  @doc "Retries teardown of a watch retained on an archived connector by exact ID only."
  @spec unwatch_archived_item(atom() | String.t(), map()) ::
          :ok | {:ok, term()} | {:error, term()}
  def unwatch_archived_item(provider, %{config_id: id} = params)
      when is_integer(id) and id > 0 do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         %ChannelConfig{provider: config_provider, kind: "data_source", archived_at: %DateTime{}} =
           config <- ChannelConfig.get(id),
         true <- config_provider == to_string(provider) || {:error, :connector_mismatch},
         true <- supports_callback?(bridge, :unwatch_item, 2) || {:error, :unsupported} do
      bridge.unwatch_item(ChannelConfig.to_runtime_config(config), params)
    else
      nil -> {:error, :channel_config_not_found}
      %ChannelConfig{} -> {:error, :connector_mismatch}
      {:error, _} = error -> error
    end
  end

  def unwatch_archived_item(_provider, _params), do: {:error, :invalid_connector_id}

  @doc "Handles a provider webhook delivery through the configured DataSource bridge."
  @spec handle_webhook(atom() | String.t(), map()) :: {:ok, term()} | {:error, term()}
  def handle_webhook(provider, payload) when is_map(payload) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :handle_webhook, 2) || {:error, :unsupported} do
      bridge.handle_webhook(config, payload)
    end
  end

  @doc "Dispatches a data-source webhook only to its enabled, provider-matching connector."
  @spec handle_webhook(atom() | String.t(), map(), pos_integer()) ::
          {:ok, term()} | {:error, term()}
  def handle_webhook(provider, payload, config_id)
      when is_map(payload) and is_integer(config_id) and config_id > 0 do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider, config_id),
         true <- supports_callback?(bridge, :handle_webhook, 2) || {:error, :unsupported} do
      bridge.handle_webhook(config, payload)
    end
  end

  @doc """
  Builds OAuth authorize URL through the configured DataSource bridge.
  Trusted `oauth_credentials: :explicit` makes supplied credentials authoritative,
  including absent secrets and empty scopes. This context is separate from provider
  params; adapters must not fall back to channel credentials in explicit mode.
  """
  @spec oauth_authorize_url(atom() | String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def oauth_authorize_url(provider, params, opts \\ []) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :oauth_authorize_url, 2) || {:error, :unsupported} do
      bridge.oauth_authorize_url(
        Map.put(config, :oauth_credentials, Keyword.get(opts, :oauth_credentials)),
        params
      )
    end
  end

  @doc """
  Exchanges legacy OAuth callback codes. Jido rejects explicit token delegation;
  canonical callers use oauth_token_endpoint/1 and Connect's generic transport so
  client material and PKCE cannot be changed by dependency defaults.
  """
  @spec oauth_exchange_code(atom() | String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def oauth_exchange_code(provider, params, opts \\ []) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :oauth_exchange_code, 2) || {:error, :unsupported} do
      bridge.oauth_exchange_code(
        Map.put(config, :oauth_credentials, Keyword.get(opts, :oauth_credentials)),
        params
      )
    end
  end

  @doc "Refreshes legacy OAuth tokens. Jido rejects explicit delegation; canonical refresh uses its profile endpoint through Connect."
  @spec oauth_refresh_token(atom() | String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def oauth_refresh_token(provider, params, opts \\ []) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :oauth_refresh_token, 2) || {:error, :unsupported} do
      bridge.oauth_refresh_token(
        Map.put(config, :oauth_credentials, Keyword.get(opts, :oauth_credentials)),
        params
      )
    end
  end

  @doc "Returns the configured bridge's secret-free OAuth token endpoint for Connect's generic token transport."
  @spec oauth_token_endpoint(atom() | String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def oauth_token_endpoint(provider, opts \\ []) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider, opts),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :oauth_token_endpoint, 1) || {:error, :unsupported} do
      bridge.oauth_token_endpoint(config)
    end
  end

  @doc "Lists default OAuth scopes through the configured DataSource bridge."
  @spec oauth_default_scopes(atom() | String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def oauth_default_scopes(provider) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- Bridge.fetch_channel_config(provider),
         true <- supports_callback?(bridge, :oauth_default_scopes, 1) || {:error, :unsupported} do
      bridge.oauth_default_scopes(config)
    end
  end

  @doc "Lists source scopes exposed by one data-source config."
  @spec list_source_scopes(atom() | String.t(), map()) :: {:ok, [map()]} | {:error, term()}
  def list_source_scopes(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params) do
      if supports_callback?(bridge, :list_source_scopes, 2) do
        bridge.list_source_scopes(config, params)
      else
        {:ok, [default_source_scope(config)]}
      end
    end
  end

  @doc "Lists provider files through the configured DataSource bridge."
  @spec list_files(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, RecordPage.t()} | {:error, term()}
  def list_files(provider, params \\ %{}, context \\ %{})
      when is_map(params) and is_map(context) do
    trusted_context = TrustedContext.normalize(context)

    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :list_files, 3) || {:error, :unsupported} do
      bridge.list_files(
        config,
        permission_projection_params(params, trusted_context),
        trusted_context
      )
      |> authorize_response(bridge, :read, trusted_context)
      |> seal_response(config)
    end
  end

  @doc "Creates a provider file through the configured DataSource bridge."
  @spec create_file(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def create_file(provider, params \\ %{}, context \\ %{})
      when is_map(params) and is_map(context) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :create_file, 3) || {:error, :unsupported} do
      bridge.create_file(config, params, TrustedContext.normalize(context))
      |> seal_response(config)
    end
  end

  @doc "Gets a provider file by id through the configured DataSource bridge."
  @spec get_file(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def get_file(provider, params \\ %{}, context \\ %{}) when is_map(params) and is_map(context) do
    trusted_context = TrustedContext.normalize(context)

    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :get_file, 3) || {:error, :unsupported} do
      bridge.get_file(
        config,
        permission_projection_params(params, trusted_context),
        trusted_context
      )
      |> authorize_response(bridge, :read, trusted_context)
      |> seal_response(config)
    end
  end

  defp move_destination_id(:root, _provider, _config_id), do: {:ok, :root}

  defp move_destination_id(%Record{kind: :folder} = folder, provider, config_id) do
    case Provenance.verify(folder) do
      {:ok, %{"provider" => ^provider, "config_id" => ^config_id, "provider_record_id" => id}}
      when is_binary(id) and byte_size(id) > 0 ->
        {:ok, id}

      {:ok, _other} ->
        {:error, :conflicting_destination_connection}

      {:error, _} = error ->
        error
    end
  end

  defp move_destination_id(_folder, _provider, _config_id),
    do: {:error, :invalid_move_destination}

  defp authorize_move(bridge, config, params, destination_id, context) do
    params = Map.put(params, "destination_id", destination_id)

    if bridge_owns_permission_checks?(bridge) do
      {:ok, params}
    else
      authorize_remote_move(bridge, config, params, context)
    end
  end

  defp authorize_remote_move(bridge, config, params, context) do
    %{"file_id" => source_id, "destination_id" => destination_id} = params
    root = ProviderCatalog.root_folder_default(config.provider)
    lookup_id = if destination_id == :root, do: root, else: destination_id

    with {:ok, %Record{id: ^source_id, kind: kind} = source} when kind in [:file, :folder] <-
           current_move_record(bridge, config, source_id, context),
         :ok <- authorize_record(bridge, source, update_rights(params), context),
         {:ok, %Record{kind: :folder} = target} <-
           current_move_record(bridge, config, lookup_id, context),
         true <- destination_id in [:root, root, target.id] || {:error, :stale_destination},
         :ok <- authorize_record(bridge, target, [:read, :edit], context) do
      {:ok,
       Map.merge(params, %{
         "destination_id" => target.id,
         "source_name" => source.name,
         "source_kind" => source.kind,
         "source_parents" => source.parent_ids,
         "destination_parents" => target.parent_ids
       })}
    else
      {:ok, _record} -> {:error, :stale_move_record}
      {:error, _} = error -> error
    end
  end

  defp current_move_record(bridge, config, id, context) do
    params =
      permission_projection_params(
        %{"file_id" => id, "fields" => "id,name,mimeType,parents"},
        context
      )

    case bridge.get_file(config, params, context) do
      {:ok, %{record: %Record{} = record}} -> {:ok, record}
      {:error, _} = error -> error
      _ -> {:error, :invalid_move_record}
    end
  end

  @provider_move_fields [
    :destination_id,
    :source_name,
    :source_kind,
    :source_parents,
    :destination_parents,
    :add_parents,
    :addParents,
    :remove_parents,
    :removeParents,
    :parents
  ]
  @provider_move_fields @provider_move_fields ++
                          Enum.map(@provider_move_fields, &Atom.to_string/1)

  @doc "Updates a provider file through the configured DataSource bridge."
  @spec update_file(Record.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def update_file(provider_or_record, params \\ %{}, context \\ %{})

  def update_file(%Record{} = record, params, context)
      when is_map(params) and is_map(context) do
    context = TrustedContext.normalize(context)

    with {:ok, claims} <- Provenance.verify(record),
         {:ok, provider} <- claim_provider(claims),
         :ok <- validate_update_destination(record, claims, params),
         params <-
           params
           |> Map.drop(@provider_move_fields)
           |> then(&update_file_params(record, claims, &1)),
         {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_update_config(provider, params),
         true <- supports_callback?(bridge, :update_file, 3) || {:error, :unsupported},
         {:ok, params} <- authorize_update(bridge, config, record, params, context) do
      bridge.update_file(config, params, context)
      |> seal_response(config)
    end
  end

  @spec update_file(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def update_file(provider, params, context)
      when is_map(params) and is_map(context) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <-
           bridge_owns_permission_checks?(bridge) ||
             {:error, {:invalid_request, :record_required}},
         true <- supports_callback?(bridge, :update_file, 3) || {:error, :unsupported} do
      bridge.update_file(config, params, TrustedContext.normalize(context))
      |> seal_response(config)
    end
  end

  defp validate_move_source(%Record{kind: kind}, %{
         "config_id" => id,
         "provider_record_id" => source_id
       })
       when kind in [:file, :folder] and is_integer(id) and id > 0 and is_binary(source_id) and
              source_id != "",
       do: :ok

  defp validate_move_source(_, _), do: {:error, :invalid_move_source}

  defp validate_update_destination(record, claims, params) do
    selectors =
      Enum.count(~w(destination_record parent_id path), &MapUtils.present_value(params, &1))

    case selectors do
      0 -> :ok
      1 -> validate_move_source(record, claims)
      _ -> {:error, :conflicting_destinations}
    end
  end

  defp resolve_update_config(provider, params) do
    if present_update_value?(params, [
         "destination_record",
         :destination_record,
         "parent_id",
         :parent_id,
         "path",
         :path
       ]) do
      case Map.get(params, "config_id") do
        id when is_integer(id) and id > 0 -> fetch_scoped_data_source_config(provider, id)
        _ -> {:error, :invalid_move_source}
      end
    else
      resolve_data_source_config(provider, params)
    end
  end

  defp authorize_update(bridge, config, record, params, context) do
    folder = MapUtils.present_value(params, "destination_record")
    parent_id = MapUtils.present_value(params, "parent_id")
    path = MapUtils.present_value(params, "path")

    case {folder, parent_id, path} do
      {nil, nil, nil} ->
        with :ok <- authorize_record(bridge, record, update_rights(params), context),
             do: {:ok, params}

      {nil, nil, path} when is_binary(path) ->
        authorize_path(bridge, config, params, path, context)

      {folder, nil, nil} ->
        with {:ok, target} <- move_destination_id(folder, config.provider, config.id) do
          authorize_move(
            bridge,
            config,
            Map.drop(params, ["destination_record", :destination_record]),
            target,
            context
          )
        end

      {nil, id, nil} when is_binary(id) and byte_size(id) > 0 ->
        authorize_move(bridge, config, Map.drop(params, ["parent_id", :parent_id]), id, context)

      _other ->
        {:error, :invalid_move_destination}
    end
  end

  defp authorize_path(bridge, config, params, "/", context),
    do: authorize_move(bridge, config, Map.drop(params, ["path", :path]), :root, context)

  defp authorize_path(bridge, config, params, path, context) do
    cond do
      bridge_owns_permission_checks?(bridge) ->
        {:ok, params}

      supports_callback?(bridge, :resolve_folder, 3) ->
        with {:ok, target} <- bridge.resolve_folder(config, path, context) do
          authorize_move(bridge, config, Map.drop(params, ["path", :path]), target, context)
        end

      true ->
        {:error, :unresolved_destination_path}
    end
  end

  @doc "Deletes the provider file identified by a canonical data-source record."
  @spec delete_file(Record.t(), map() | TrustedContext.t()) :: {:ok, map()} | {:error, term()}
  def delete_file(%Record{} = record, context \\ %{}) when is_map(context) do
    with {:ok, claims} <- Provenance.verify(record),
         {:ok, provider} <- claim_provider(claims),
         params <- delete_file_params(record, claims),
         {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :delete_file, 3) || {:error, :unsupported},
         :ok <- authorize_record(bridge, record, [:delete], context) do
      bridge.delete_file(config, params, TrustedContext.normalize(context))
    end
  end

  @doc "Searches provider files through the configured DataSource bridge."
  @spec search_files(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, RecordPage.t()} | {:error, term()}
  def search_files(provider, params \\ %{}, context \\ %{})
      when is_map(params) and is_map(context) do
    trusted_context = TrustedContext.normalize(context)

    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :search_files, 3) || {:error, :unsupported} do
      bridge.search_files(
        config,
        permission_projection_params(params, trusted_context),
        trusted_context
      )
      |> authorize_response(bridge, :read, trusted_context)
      |> seal_response(config)
    end
  end

  @doc "Downloads a provider document through the configured DataSource bridge."
  @spec download_document(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def download_document(provider, params \\ %{}, context \\ %{})
      when is_map(params) and is_map(context) do
    {fields, params} = Map.pop(params, "required_record_fields", [])
    context = TrustedContext.normalize(context)

    with :ok <- validate_download_fields(fields),
         {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :download_document, 3) || {:error, :unsupported} do
      acquire_download(bridge, config, params, context, Enum.uniq(fields))
    end
  end

  @source_metadata_fields ~w(name url source_mime_type parents)

  defp validate_download_fields(fields) when is_list(fields) do
    if Enum.all?(fields, &(&1 in @source_metadata_fields)),
      do: :ok,
      else: {:error, :invalid_download_fields}
  end

  defp validate_download_fields(_fields), do: {:error, :invalid_download_fields}

  defp acquire_download(bridge, config, params, context, []) do
    bridge.download_document(config, params, context)
    |> seal_response(config)
  end

  defp acquire_download(bridge, config, params, context, fields) do
    params = Map.put(params, "required_record_fields", fields)

    case bridge.download_document(config, params, context) do
      {:ok, %{record: %Record{kind: :file} = downloaded} = result} ->
        complete_download(result, downloaded, fields, bridge, config, params, context)

      response ->
        seal_response(response, config)
    end
  end

  defp complete_download(result, downloaded, fields, bridge, config, params, context) do
    with true <- downloaded.id == params["file_id"] || {:error, :invalid_source_snapshot},
         {:ok, source, acquired} <- download_fields(result, downloaded) do
      {source, acquired} =
        fill_download_metadata(source, acquired, fields, bridge, config, context)

      case seal_download(source, downloaded, config, acquired, fields) do
        {:ok, record} -> {:ok, put_download_record(result, record)}
        error -> error
      end
    end
  end

  defp put_download_record(result, record) do
    result
    |> Map.drop([:source_record, :acquired_record_fields])
    |> Map.put(:record, record)
  end

  defp download_fields(
         %{source_record: %Record{kind: :file, id: id} = source} = result,
         %{id: id} = downloaded
       ) do
    acquired = Enum.uniq(Map.get(result, :acquired_record_fields, []) ++ present_fields(source))
    record = merge_download_fields(%{downloaded | mime_type: nil}, source, acquired)
    {:ok, record, Enum.uniq(acquired ++ present_fields(record))}
  end

  defp download_fields(%{source_record: _}, _downloaded), do: {:error, :invalid_source_snapshot}

  defp download_fields(result, downloaded) do
    source = %{downloaded | mime_type: nil}

    {:ok, source,
     Enum.uniq(Map.get(result, :acquired_record_fields, []) ++ present_fields(source))}
  end

  defp present_fields(record) do
    Enum.filter(@source_metadata_fields, fn
      "parents" -> not is_nil(record.parent_id) or record.parent_ids not in [nil, []]
      "source_mime_type" -> is_binary(record.mime_type) and record.mime_type != ""
      "name" -> is_binary(record.name) and record.name != ""
      "url" -> is_binary(record.url) and record.url != ""
    end)
  end

  defp fill_download_metadata(source, acquired, fields, bridge, config, context) do
    missing = fields -- acquired

    if missing != [] and supports_callback?(bridge, :get_file, 3) do
      metadata_params = %{
        "file_id" => source.id,
        "include_permissions" => false,
        "required_record_fields" => missing
      }

      case bridge.get_file(config, metadata_params, context) do
        {:ok, %{record: %Record{kind: :file, id: id} = metadata}} when id == source.id ->
          source = merge_download_fields(source, metadata, missing)
          acquired = Enum.uniq(acquired ++ ~w(url parents) ++ present_fields(source))
          {source, acquired}

        _other ->
          {source, acquired}
      end
    else
      {source, acquired}
    end
  end

  defp merge_download_fields(record, other, fields) do
    Enum.reduce(fields, record, fn
      "parents", record ->
        %{record | parent_id: other.parent_id, parent_ids: other.parent_ids}

      "source_mime_type", record ->
        %{record | mime_type: other.mime_type}

      field, record ->
        key = String.to_existing_atom(field)
        Map.put(record, key, Map.fetch!(other, key))
    end)
  end

  defp seal_download(source, downloaded, config, acquired, fields) do
    attrs =
      (source.attributes || %{})
      |> Map.merge(Map.take(downloaded.attributes || %{}, ["encoding", :encoding]))
      |> Map.put("provider", config.provider)
      |> Map.put("config_id", to_string(config.id))
      |> Map.put("provider_record_id", source.id)

    source = %{source | attributes: attrs}

    claims = download_claims(source, config, acquired, fields)

    with {:ok, permissions} <- seal_permissions(source.permissions, config),
         {:ok, sealed} <-
           Provenance.seal(%{source | permissions: permissions}, claims) do
      {:ok,
       %{
         sealed
         | content: downloaded.content,
           mime_type: downloaded.mime_type || source.mime_type,
           size: downloaded.size || source.size,
           materialization_handle: downloaded.materialization_handle
       }}
    end
  end

  defp download_claims(source, config, acquired, fields) do
    claims = provenance_claims(config)

    with [] <- @source_metadata_fields -- fields,
         [] <- @source_metadata_fields -- acquired,
         name when is_binary(name) and name != "" <- source.name,
         mime_type when is_binary(mime_type) and mime_type != "" <- source.mime_type do
      metadata = %{
        "name" => name,
        "url" => source.url,
        "mime_type" => mime_type,
        "parent_ids" => source.parent_ids || []
      }

      Map.put(
        claims,
        "source_metadata",
        Map.reject(metadata, fn {_key, value} -> is_nil(value) end)
      )
    else
      _ -> claims
    end
  end

  @doc "Lists provider file permissions through the configured DataSource bridge."
  @spec list_permissions(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, RecordPage.t()} | {:error, term()}
  def list_permissions(provider, params, context \\ %{})
      when is_map(params) and is_map(context) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :list_permissions, 3) || {:error, :unsupported} do
      bridge.list_permissions(config, params, TrustedContext.normalize(context))
      |> seal_response(config)
    end
  end

  @doc "Replaces provider file permissions through the configured DataSource bridge."
  @spec replace_permissions(atom() | String.t(), map(), map() | TrustedContext.t()) ::
          {:ok, map()} | {:error, term()}
  def replace_permissions(provider, params, context \\ %{})
      when is_map(params) and is_map(context) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :replace_permissions, 3) || {:error, :unsupported},
         {:ok, result} <-
           bridge.replace_permissions(config, params, TrustedContext.normalize(context))
           |> seal_response(config),
         :ok <- sync_permission_projection(result, provider, config, context) do
      {:ok, result}
    end
  end

  @doc """
  Applies incremental direct permission changes to a provenance-verified Record.

  Provider, configuration, and file identity always come from signed provenance;
  caller-supplied identity fields are discarded before bridge delegation.
  """
  def update_permissions(%Record{} = record, changes, context \\ %{})
      when is_map(changes) and is_map(context) do
    with {:ok, claims} <- Provenance.verify(record),
         {:ok, provider} <- claim_provider(claims),
         params <- update_file_params(record, claims, changes),
         {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :update_permissions, 3) || {:error, :unsupported},
         :ok <- authorize_record(bridge, record, [:manage], context),
         {:ok, result} <-
           bridge.update_permissions(config, params, TrustedContext.normalize(context)),
         result <-
           result
           |> Map.put(:record, record)
           |> Map.put(:provider, to_string(provider))
           |> Map.put(:config_id, config.id)
           |> Map.put(:file_id, Map.fetch!(claims, "provider_record_id")),
         {:ok, result} <- seal_response({:ok, result}, config),
         :ok <- sync_permission_projection(result, provider, config, context) do
      {:ok, result}
    end
  end

  @doc "Fetches provider channel stats through the configured DataSource bridge."
  @spec channel_stats(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def channel_stats(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :channel_stats, 2) || {:error, :unsupported} do
      bridge.channel_stats(config, params)
    end
  end

  @doc "Fetches provider export options (native mime -> export mime types)."
  @spec export_options(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def export_options(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :export_options, 2) || {:error, :unsupported} do
      bridge.export_options(config, params)
    else
      {:error, :unsupported} -> {:ok, %{native_types: [], export_formats_by_native_type: %{}}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Inspects spreadsheet metadata and tabs through the configured DataSource bridge."
  @spec sheet_inspect(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_inspect(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_inspect, 2) || {:error, :unsupported} do
      bridge.sheet_inspect(config, params)
      |> seal_response(config)
    end
  end

  @doc "Reads cell values from a spreadsheet range through the configured DataSource bridge."
  @spec sheet_get(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_get(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_get, 2) || {:error, :unsupported} do
      bridge.sheet_get(config, params)
      |> seal_response(config)
    end
  end

  @doc "Creates a spreadsheet through the configured DataSource bridge."
  @spec sheet_create(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_create(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_create, 2) || {:error, :unsupported} do
      bridge.sheet_create(config, params)
      |> seal_response(config)
    end
  end

  @doc "Adds a tab to a spreadsheet through the configured DataSource bridge."
  @spec sheet_add_tab(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_add_tab(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_add_tab, 2) || {:error, :unsupported} do
      bridge.sheet_add_tab(config, params)
      |> seal_response(config)
    end
  end

  @doc "Updates values in a spreadsheet through the configured DataSource bridge."
  @spec sheet_update_values(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_update_values(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_update_values, 2) || {:error, :unsupported} do
      bridge.sheet_update_values(config, params)
      |> seal_response(config)
    end
  end

  @doc "Appends values in a spreadsheet through the configured DataSource bridge."
  @spec sheet_append_values(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_append_values(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_append_values, 2) || {:error, :unsupported} do
      bridge.sheet_append_values(config, params)
      |> seal_response(config)
    end
  end

  @doc "Clears values in a spreadsheet through the configured DataSource bridge."
  @spec sheet_clear_values(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_clear_values(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_clear_values, 2) || {:error, :unsupported} do
      bridge.sheet_clear_values(config, params)
      |> seal_response(config)
    end
  end

  @doc "Deletes a spreadsheet tab through the configured DataSource bridge."
  @spec sheet_delete_tab(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def sheet_delete_tab(provider, params \\ %{}) when is_map(params) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider),
         {:ok, config} <- resolve_data_source_config(provider, params),
         true <- supports_callback?(bridge, :sheet_delete_tab, 2) || {:error, :unsupported} do
      bridge.sheet_delete_tab(config, params)
      |> seal_response(config)
    end
  end

  @doc """
  Seals successful canonical Records issued by a trusted data-source bridge.

  Used by synchronous operations and verified provider-change processing. This
  is not an authorization boundary: callers must not pass untrusted requests,
  synthetic fallback Records, or tombstones as successful provider records.
  """
  @spec seal_response(term(), map()) :: term()
  def seal_response({:ok, payload}, %ChannelConfig{} = config) do
    seal_value(payload, config)
  end

  def seal_response(other, _config), do: other

  defp seal_value(%RecordPage{records: records} = page, %ChannelConfig{} = config)
       when is_list(records) do
    with {:ok, records} <- seal_list(page.records, config) do
      {:ok, %{page | records: records}}
    end
  end

  defp seal_value(%RecordPage{} = page, _config), do: {:ok, page}

  defp seal_value(%Record{} = record, %ChannelConfig{} = config) do
    case seal_permissions(record.permissions, config) do
      {:ok, permissions} ->
        Provenance.seal(%{record | permissions: permissions}, provenance_claims(config))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp seal_value(%{} = map, %ChannelConfig{} = config) do
    map
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case seal_value(value, config) do
        {:ok, sealed} -> {:cont, {:ok, Map.put(acc, key, sealed)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp seal_value(list, %ChannelConfig{} = config) when is_list(list), do: seal_list(list, config)
  defp seal_value(value, _config), do: {:ok, value}

  defp seal_permissions(nil, _config), do: {:ok, nil}

  defp seal_permissions(permissions, config) when is_list(permissions),
    do: seal_list(permissions, config)

  defp seal_permissions(permissions, _config), do: {:ok, permissions}

  defp seal_list(list, config) do
    Enum.reduce_while(list, {:ok, []}, fn value, {:ok, acc} ->
      case seal_value(value, config) do
        {:ok, sealed} -> {:cont, {:ok, [sealed | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp provenance_claims(%ChannelConfig{id: id, provider: provider}) do
    %{"provider" => provider, "config_id" => id}
  end

  defp authorize_response({:ok, %RecordPage{records: records} = page}, bridge, right, context)
       when is_list(records) do
    context = TrustedContext.normalize(context)

    if bridge_owns_permission_checks?(bridge) or context.skip_permissions do
      {:ok, page}
    else
      records = Authorization.filter(context.actor, records, right)

      {:ok,
       %{page | records: records, stats: Map.put(page.stats || %{}, :returned, length(records))}}
    end
  end

  defp authorize_response({:ok, %{record: %Record{} = record} = payload}, bridge, right, context) do
    with :ok <- authorize_record(bridge, record, [right], context) do
      {:ok, payload}
    end
  end

  defp authorize_response({:ok, _payload}, _bridge, _right, _context),
    do: {:error, {:invalid_bridge_response, :authorization_required}}

  defp authorize_response(other, _bridge, _right, _context), do: other

  defp permission_projection_params(params, %TrustedContext{skip_permissions: true}) do
    put_include_permissions(params, explicitly_requested_permissions?(params))
  end

  defp permission_projection_params(params, %TrustedContext{}),
    do: put_include_permissions(params, true)

  defp explicitly_requested_permissions?(params) do
    Map.get(params, "include_permissions") == true or
      Map.get(params, :include_permissions) == true
  end

  defp put_include_permissions(params, value) do
    params
    |> Map.delete(:include_permissions)
    |> Map.put("include_permissions", value)
  end

  defp authorize_record(bridge, %Record{} = record, rights, context) when is_list(rights) do
    context = TrustedContext.normalize(context)

    cond do
      rights == [] ->
        {:error, {:invalid_request, :changes_required}}

      bridge_owns_permission_checks?(bridge) ->
        :ok

      context.skip_permissions ->
        :ok

      Enum.all?(rights, &Authorization.can?(context.actor, record, &1)) ->
        :ok

      true ->
        {:error, :unauthorized}
    end
  end

  defp bridge_owns_permission_checks?(bridge) do
    function_exported?(bridge, :owns_permission_checks?, 0) and
      bridge.owns_permission_checks?() == true
  end

  defp update_rights(params) do
    rights = []

    rights =
      if present_update_value?(params, [
           "name",
           :name,
           "content",
           :content,
           "mime_type",
           :mime_type
         ]), do: [:edit | rights], else: rights

    rights =
      if present_update_value?(params, ["path", :path, "parent_id", :parent_id, "destination_id"]),
         do: [:move | rights],
         else: rights

    Enum.uniq(rights)
  end

  defp present_update_value?(params, keys), do: Enum.any?(keys, &Map.has_key?(params, &1))

  defp resolve_data_source_config(provider, params) do
    case normalize_config_id(params) do
      {:ok, id} -> fetch_scoped_data_source_config(provider, id)
      :error -> fetch_unscoped_data_source_config(provider)
    end
  end

  defp fetch_unscoped_data_source_config(provider), do: Bridge.fetch_channel_config(provider)

  defp delete_file_params(_record, claims) do
    %{"file_id" => Map.fetch!(claims, "provider_record_id")}
    |> maybe_put("config_id", Map.get(claims, "config_id"))
  end

  defp update_file_params(record, claims, params) do
    params
    |> Enum.reject(fn {key, _value} ->
      key in ["provider", :provider, "file_id", :file_id, "config_id", :config_id]
    end)
    |> Map.new()
    |> drop_copied_record_path(record)
    |> Map.put("file_id", Map.fetch!(claims, "provider_record_id"))
    |> maybe_put("config_id", Map.get(claims, "config_id"))
  end

  # A folder path can name a real destination even when it matches the source label.
  defp drop_copied_record_path(params, %Record{kind: :folder}), do: params

  defp drop_copied_record_path(params, %Record{} = record) do
    case Map.get(params, "path") || Map.get(params, :path) do
      path when is_binary(path) ->
        if path in current_record_paths(record),
          do: Map.drop(params, ["path", :path]),
          else: params

      _other ->
        params
    end
  end

  defp current_record_paths(%Record{} = record) do
    attrs = record.attributes || %{}

    [
      record.path,
      Map.get(attrs, "relative_path"),
      Map.get(attrs, :relative_path),
      Map.get(attrs, "source"),
      Map.get(attrs, :source)
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp claim_provider(claims) do
    case Map.get(claims, "provider") do
      provider when is_binary(provider) and provider != "" -> {:ok, provider}
      _ -> {:error, {:invalid_record, :provider_required}}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize_config_id(params) do
    case Map.get(params, "config_id") || Map.get(params, :config_id) do
      id when is_integer(id) ->
        {:ok, id}

      id when is_binary(id) ->
        case Integer.parse(id) do
          {int_id, ""} -> {:ok, int_id}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp fetch_scoped_data_source_config(provider, id) do
    case Zaq.Repo.get(ChannelConfig, id) do
      %ChannelConfig{provider: prov, kind: "data_source", enabled: true} = config ->
        ensure_provider_match(config, provider, prov)

      %ChannelConfig{provider: prov, kind: "data_source", enabled: false} ->
        {:error, {:channel_disabled, prov}}

      _ ->
        {:error, {:channel_not_configured, provider}}
    end
  end

  defp ensure_provider_match(config, provider, scoped_provider) do
    if to_string(scoped_provider) == to_string(provider) do
      {:ok, config}
    else
      {:error, {:channel_not_configured, provider}}
    end
  end

  @doc "Returns globally required datasource capabilities."
  @spec required_capabilities() :: [atom()]
  def required_capabilities, do: @required_capabilities

  @doc "Returns capability labels for BO and diagnostics."
  @spec capability_meta() :: map()
  def capability_meta, do: @capability_meta

  @doc "Normalizes export format map values (native mime => non-empty unique mime types)."
  @spec normalize_export_formats_map(map()) :: map()
  def normalize_export_formats_map(map) when is_map(map) do
    Enum.reduce(map, %{}, fn
      {native_mime, mime_types}, acc when is_binary(native_mime) and is_list(mime_types) ->
        values =
          mime_types
          |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
          |> Enum.uniq()

        if values == [], do: acc, else: Map.put(acc, native_mime, values)

      _, acc ->
        acc
    end)
  end

  def normalize_export_formats_map(_), do: %{}

  @doc "Returns connector capability resolution for a provider."
  @spec capability_snapshot(atom() | String.t(), map()) :: {:ok, map()} | {:error, term()}
  def capability_snapshot(provider, params \\ %{}),
    do: Bridge.capability_snapshot(provider, params)

  @doc "Synchronizes runtime processes when a datasource config changes."
  @spec sync_config_runtime(map() | nil, map()) :: :ok | {:error, term()}
  def sync_config_runtime(before_config, %{provider: provider} = after_config) do
    with {:ok, bridge} <- Bridge.resolve_bridge(provider) do
      if supports_callback?(bridge, :sync_runtime, 2) do
        bridge.sync_runtime(before_config, after_config)
      else
        Bridge.sync_config_runtime(before_config, after_config)
      end
    end
  end

  @doc "Synchronizes runtime from the canonical DB config for provider."
  @spec sync_provider_runtime(atom() | String.t()) :: :ok | {:error, term()}
  def sync_provider_runtime(provider) do
    with {:ok, config} <- Bridge.fetch_any_channel_config(provider),
         {:ok, bridge} <- Bridge.resolve_bridge(provider) do
      Bridge.dispatch_provider_runtime_sync(bridge, config)
    end
  end

  defp sync_permission_projection(result, provider, config, context) do
    case Map.get(result, :affected_file_ids) || Map.get(result, "affected_file_ids") do
      affected_file_ids when is_list(affected_file_ids) ->
        :ingestion
        |> Helper.build_and_dispatch_invoke_event(
          %{
            provider: to_string(provider),
            config_id: config.id,
            affected_file_ids: affected_file_ids
          },
          :sync_data_source_permission_projection,
          TrustedContext.event_builder_opts(context)
        )
        |> Map.get(:response)

      _other ->
        :ok
    end
  end

  defp supports_callback?(bridge, fun, arity)
       when is_atom(bridge) and is_atom(fun) and is_integer(arity) do
    Code.ensure_loaded?(bridge) and function_exported?(bridge, fun, arity)
  end

  defp default_source_scope(config) do
    %{
      provider: config.provider,
      config_id: config.id,
      scope_id: to_string(config.id),
      label: config.name,
      filters: %{}
    }
  end
end
