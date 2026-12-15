defmodule Zaq.Channels.JidoConnectBridge do
  @moduledoc """
  DataSource bridge for jido_connect-backed providers.

  Credentials and grants are resolved exclusively through `Zaq.Engine.Connect`
  and mapped to runtime contracts by `Zaq.Channels.JidoConnectBridge.RuntimeMapper`.

  For data-source watches, this bridge owns provider-facing calls and webhook
  normalization only. Durable watch-channel state, checkpoints, and renewal are
  delegated to `Zaq.Engine.DataSources`; changed-record filtering and deletion
  are delegated to `Zaq.Ingestion` through Engine.

  Drive listings resolve `/` to the selected connection's catalog root unless
  the caller supplies a parent filter. Child paths are opaque folder IDs and
  exclude shared items outside that folder.

  JWT bearer grant refresh is intentionally synchronous during runtime context
  resolution so tools execute with a fresh token on the same request path.
  If minting or cache persistence fails, the bridge degrades to the existing
  grant instead of failing the request.

  ## Adding a provider connector in this bridge

  Use this path when the provider should run on the jido_connect implementation
  bridge.

  1. Enable or build the connector.
     - Enable an existing `jido_connect_*` provider connector when available.
     - If missing, build a new connector/integration in the jido_connect layer.
     - Ensure the provider exposes action/trigger tool ids that this bridge can
       resolve through `resolve_action_spec/3` and webhook trigger resolution.

  2. Surface the provider in Data Sources configuration.
     - Add/update the BO Data Sources provider entry so users can select it.
     - Ensure provider/channel configuration resolves to this bridge via
       `Zaq.Channels.Bridge` mapping (in `config.exs`).

  3. Configure provider auth and verify behavior.
     - Configure credential/grant records through `Zaq.Engine.Connect` (via BO screens).
     - Validate OAuth profile and required scopes when the provider uses OAuth.
     - Verify end-to-end actions used by this bridge: list/get/create/update/
        delete/search/download files, permissions listing, collection watch,
        collection change listing, webhook receive, and export options as
        applicable.

  4. Update field normalization when needed.
     - Review `Zaq.Channels.JidoConnectBridge.FieldNormalization` for provider-
       specific query, field, or mime-type normalization needs.
     - Add normalization only when connector contracts differ from ZAQ-facing
       params; keep connector-specific logic isolated there.
  """

  @behaviour Zaq.Channels.Bridge
  @behaviour Zaq.Channels.DataSourceBridge
  use Zaq.Channels.Bridge

  alias Jido.Connect.Authorization
  alias Jido.Connect.Catalog.ToolEntry
  alias Jido.Connect.Error.{ProviderError, ValidationError}
  alias Jido.Connect.Google.ServiceAccount
  alias Zaq.Channels.Bridge
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.JidoConnectBridge.FieldNormalization
  alias Zaq.Channels.JidoConnectBridge.RuntimeMapper
  alias Zaq.Channels.JidoConnectBridge.WebhookWorker
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Channels.ProviderCatalog
  alias Zaq.Engine.ChannelConfig

  alias Zaq.Contracts.Sheets.{
    CellMatrix,
    CellRange,
    SheetMutationResult,
    SheetTabRef,
    SpreadsheetRef
  }

  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Engine.Connect
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Repo
  alias Zaq.Utils.Map, as: MapUtils
  alias Zaq.Utils.Scopes
  require Logger

  @drive_update "google.drive.file.update"
  @provider_read_permissions MapSet.new(["read", "reader", "commenter"])
  @provider_edit_permissions MapSet.new([
                               "edit",
                               "write",
                               "writer",
                               "owner",
                               "organizer",
                               "fileorganizer"
                             ])

  @impl true
  def auth_handshake(config, params) when is_map(config) and is_map(params),
    do: {:error, :unsupported}

  @impl true
  def list_resources(config, params) when is_map(config) and is_map(params) do
    list_files(config, params)
  end

  @doc "Exposes the provider root separately from the stable config-backed scope identity."
  @impl true
  @spec list_source_scopes(map(), map()) :: {:ok, [map()]}
  def list_source_scopes(config, _params) when is_map(config) do
    {:ok,
     [
       %{
         provider: config.provider,
         config_id: config.id,
         scope_id: to_string(config.id),
         label: config.name,
         filters: %{"parent" => ProviderCatalog.root_folder_default(config.provider)}
       }
     ]}
  end

  @impl true
  def list_files(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    with {:ok, scoped_params} <- resolve_list_path(config, params),
         list_params =
           scoped_params
           |> maybe_embed_permissions_projection(config)
           |> maybe_apply_standard_list_filters(),
         {:ok, payload} <- invoke_intent(config, :list_items, list_params) do
      map_file_page(payload, config, list_params)
    end
  end

  @impl true
  def create_file(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :create_item, params),
         {:ok, record} <- map_file_from_payload(payload, config, params) do
      {:ok, %{status: "created", record: record}}
    end
  end

  @impl true
  def get_file(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    {fields, params} = Map.pop(params, "required_record_fields", [])
    params = select_metadata_fields(config, params, fields)

    with :ok <- validate_drive_scope(config, params),
         {:ok, payload} <- invoke_intent(config, :get_item_metadata, params),
         {:ok, record} <- map_file_from_payload(payload, config, params) do
      {:ok, %{record: record}}
    end
  end

  defp select_metadata_fields(%{provider: "google_drive"}, params, [_ | _] = fields) do
    with {:ok, action} <- resolve_action("google_drive", :get_item_metadata),
         true <- action_supports_input?("google_drive", action, :fields) do
      projection =
        fields
        |> Enum.flat_map(fn
          "name" -> ["name"]
          "url" -> ["webViewLink"]
          "source_mime_type" -> ["mimeType"]
          "parents" -> ["parents"]
          _ -> []
        end)
        |> Enum.concat(["id", "mimeType"])
        |> Enum.uniq()
        |> Enum.join(",")

      put_provider_param(params, :fields, projection)
    else
      _ -> params
    end
  end

  defp select_metadata_fields(config, params, _fields),
    do: maybe_embed_permissions_projection(params, config, :get_item_metadata)

  @impl true
  def update_file(config, params, context \\ %{})

  def update_file(
        %{provider: "google_drive"} = config,
        %{"destination_id" => _, "source_kind" => kind} = params,
        _context
      )
      when kind in [:file, :folder] do
    with :ok <- validate_drive_move_changes(params),
         {:ok, payload} <- invoke_intent(config, :update_item, move_params(params, kind)),
         {:ok, record} <- map_file_from_payload(payload, config) do
      {:ok, %{status: "updated", record: record}}
    end
  end

  def update_file(_config, %{"destination_id" => _}, _context), do: {:error, :unsupported}

  def update_file(config, params, _context) when is_map(config) do
    with {:ok, payload} <- invoke_intent(config, :update_item, provider_params(params)),
         {:ok, record} <- map_file_from_payload(payload),
         :ok <- confirm_rename(config, params, record) do
      {:ok, %{status: "updated", record: record}}
    end
  end

  defp confirm_rename(%{provider: "google_drive"}, params, record) do
    name = param_get(params, :name)

    if is_nil(name) or (record.id == param_get(params, :file_id) and record.name == name),
      do: :ok,
      else: {:error, :rename_not_confirmed}
  end

  defp confirm_rename(_, _, _), do: :ok

  defp move_params(params, kind) do
    params
    |> Map.take(~w(file_id destination_id source_parents source_name destination_parents))
    |> Map.put("source_kind", to_string(kind))
    |> maybe_put_attr("name", MapUtils.present_value(params, "name"))
  end

  defp validate_drive_move_changes(params) do
    if Enum.any?(["content", :content, "mime_type", :mime_type], &Map.has_key?(params, &1)),
      do: {:error, :unsupported_move_changes},
      else: :ok
  end

  @impl true
  def delete_file(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :delete_item, provider_params(params)) do
      {:ok, %{status: "deleted", result: payload}}
    end
  end

  @impl true
  def search_files(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    with {:ok, scoped} <- resolve_list_path(config, params),
         projected = scoped |> maybe_embed_permissions_projection(config) |> scope_search(config),
         {:ok, payload} <- invoke_intent(config, :search_items, projected) do
      map_file_page(payload, config, projected)
    end
  end

  @impl true
  def sheet_inspect(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_inspect, params) do
      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{"subtype" => "spreadsheet", "tabs" => map_sheet_tabs(payload)}
        )

      {:ok, %{record: record}}
    end
  end

  @impl true
  def sheet_get(config, params) when is_map(config) and is_map(params) do
    params = ensure_sheet_get_default_range(params)

    with {:ok, payload} <- invoke_intent(config, :sheet_get, params) do
      range = map_cell_range(payload, params)
      matrix = map_cell_matrix(payload)

      record =
        build_spreadsheet_record(payload, params,
          content: matrix.values,
          extra_attributes: %{
            "subtype" => "spreadsheet",
            "range" => range.a1,
            "major_dimension" => range.major_dimension
          }
        )

      {:ok, %{record: record}}
    end
  end

  @impl true
  def sheet_create(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_create, params) do
      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{"subtype" => "spreadsheet"}
        )

      {:ok, %{status: "created", record: record}}
    end
  end

  @impl true
  def sheet_add_tab(config, params) when is_map(config) and is_map(params) do
    case invoke_intent(config, :sheet_add_tab, params) do
      {:ok, payload} ->
        sheet_add_tab_success(payload, params)

      {:error, reason} = error ->
        maybe_retry_sheet_add_with_suffix(config, params, reason, error)
    end
  end

  @impl true
  def sheet_update_values(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_update_values, params) do
      mutation = map_sheet_mutation_result(payload)

      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{
            "subtype" => "spreadsheet",
            "mutation" => mutation_to_map(mutation)
          }
        )

      {:ok, %{status: "updated", record: record}}
    end
  end

  @impl true
  def sheet_append_values(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_append_values, params) do
      mutation = map_sheet_mutation_result(payload)

      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{
            "subtype" => "spreadsheet",
            "mutation" => mutation_to_map(mutation)
          }
        )

      {:ok, %{status: "appended", record: record}}
    end
  end

  @impl true
  def sheet_clear_values(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_clear_values, params) do
      mutation = map_sheet_mutation_result(payload)

      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{
            "subtype" => "spreadsheet",
            "mutation" => mutation_to_map(mutation)
          }
        )

      {:ok, %{status: "cleared", record: record}}
    end
  end

  @impl true
  def sheet_delete_tab(config, params) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :sheet_delete_tab, params) do
      tab = map_sheet_tab_ref(payload)

      record =
        build_spreadsheet_record(payload, params,
          content: nil,
          extra_attributes: %{
            "subtype" => "spreadsheet",
            "tab" => tab_to_map(tab)
          }
        )

      {:ok, %{status: "deleted", record: record}}
    end
  end

  @impl true
  def download_document(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    {fields, params} = Map.pop(params, "required_record_fields", [])
    params = maybe_apply_default_export_mime_type(config, params)

    with {:ok, payload} <- invoke_intent(config, :download_items, params),
         {:ok, record} <- map_downloaded_document_record(payload, params) do
      {:ok, downloaded_result(record, payload, fields)}
    end
  end

  defp downloaded_result(record, _payload, []), do: %{record: record}

  defp downloaded_result(record, payload, _fields) do
    case read_any(payload, [:file, "file"]) do
      %{} = raw ->
        case map_file_from_payload(raw) do
          {:ok, %Record{id: id} = source} when id == record.id ->
            %{
              record: record,
              source_record: source,
              acquired_record_fields: acquired_download_fields(raw)
            }

          _other ->
            %{record: record}
        end

      _other ->
        %{record: record}
    end
  end

  defp acquired_download_fields(raw) do
    fields = [
      {"url", ["web_view_link", :web_view_link, "web_url", :web_url]},
      {"parents", ["parents", :parents, "parent_id", :parent_id, "parent", :parent]}
    ]

    for {field, keys} <- fields, Enum.any?(keys, &Map.has_key?(raw, &1)), do: field
  end

  @impl true
  def export_options(config, params) when is_map(config) and is_map(params) do
    case invoke_intent(config, :get_export_options, params) do
      {:ok, payload} ->
        normalized =
          payload
          |> extract_export_formats_map()
          |> DataSourceBridge.normalize_export_formats_map()

        {:ok,
         %{
           native_types: Map.keys(normalized) |> Enum.sort(),
           export_formats_by_native_type: normalized
         }}

      _ ->
        default_export_options_response()
    end
  end

  defp extract_export_formats_map(payload) when is_map(payload) do
    about = read_any(payload, [:about, "about"]) || %{}

    read_any(about, [:export_formats, "export_formats"]) ||
      read_any(payload, [:export_formats, "export_formats"]) ||
      %{}
  end

  defp extract_export_formats_map(_), do: %{}

  defp default_export_options_response,
    do: {:ok, %{native_types: [], export_formats_by_native_type: %{}}}

  @impl true
  def list_permissions(config, params, _context \\ %{}) when is_map(config) and is_map(params) do
    with {:ok, payload} <- invoke_intent(config, :list_principals, params) do
      {permissions, complete?} = permission_entries(payload)
      next_cursor = read_stringish(payload, [:next_page_token, "next_page_token"])
      page_size = map_get_integer(params, [:page_size, "page_size"])

      {:ok,
       %RecordPage{
         resource_type: :permission,
         records: Enum.map(permissions, &map_permission_record/1),
         pagination: %{
           cursor: next_cursor,
           has_more?: is_binary(next_cursor) and next_cursor != "",
           page_size: page_size,
           pages_loaded: 1,
           truncated?: false
         },
         stats: %{scanned: length(permissions), returned: length(permissions)},
         filters: map_get_map(params, [:filters, "filters"]),
         metadata: if(complete?, do: %{}, else: %{incomplete_permission_projection?: true})
       }}
    end
  end

  defp map_file_from_payload(payload, config \\ nil, params \\ %{})

  defp map_file_from_payload(payload, config, params) when is_map(payload) do
    raw = read_any(payload, [:file, "file", :folder, "folder"]) || payload

    if is_map(raw) do
      {:ok, map_file_record(raw, config, params)}
    else
      {:error, :unsupported}
    end
  rescue
    _ -> {:error, :unsupported}
  end

  defp map_file_from_payload(_, _config, _params), do: {:error, :unsupported}

  defp map_downloaded_document_record(payload, params) when is_map(payload) and is_map(params) do
    with content_payload when is_map(content_payload) <-
           read_any(payload, [:file_content, "file_content"]),
         file_id when is_binary(file_id) and file_id != "" <-
           resolve_downloaded_file_id(content_payload, params) do
      {:ok, build_downloaded_record(file_id, content_payload, payload)}
    else
      _ -> {:error, :unsupported}
    end
  end

  defp map_downloaded_document_record(_, _), do: {:error, :unsupported}

  defp map_spreadsheet_ref(payload) when is_map(payload) do
    source = read_any(payload, [:spreadsheet, "spreadsheet"]) || payload

    %SpreadsheetRef{
      id:
        read_stringish(source, [
          :spreadsheet_id,
          "spreadsheet_id",
          :spreadsheetId,
          "spreadsheetId",
          :file_id,
          "file_id",
          :id,
          "id"
        ]) || "unknown",
      provider: read_stringish(payload, [:provider, "provider"]),
      title: read_stringish(source, [:title, "title", :name, "name"]),
      revision: read_stringish(source, [:revision, "revision", :etag, "etag"])
    }
  end

  defp map_spreadsheet_ref(_), do: %SpreadsheetRef{id: "unknown"}

  defp map_spreadsheet_ref(payload, params) when is_map(params) do
    base = map_spreadsheet_ref(payload)

    if base.id == "unknown" do
      %{
        base
        | id: read_stringish(params, [:spreadsheet_id, "spreadsheet_id"]) || "unknown"
      }
    else
      base
    end
  end

  defp map_sheet_tab_ref(payload) when is_map(payload) do
    source = read_any(payload, [:sheet, "sheet", :tab, "tab"]) || payload

    source =
      case read_any(source, [:properties, "properties"]) do
        props when is_map(props) -> props
        _ -> source
      end

    %SheetTabRef{
      sheet_id:
        read_stringish(source, [:sheet_id, "sheet_id", :sheetId, "sheetId", :id, "id"]) ||
          "unknown",
      title: read_stringish(source, [:title, "title", :name, "name"]),
      index: read_integer(source, [:index, "index"])
    }
  end

  defp map_sheet_tab_ref(_), do: %SheetTabRef{sheet_id: "unknown"}

  defp map_sheet_tabs(payload) when is_map(payload) do
    case read_any(payload, [:spreadsheet, "spreadsheet"]) do
      spreadsheet when is_map(spreadsheet) ->
        case read_any(spreadsheet, [:sheets, "sheets"]) do
          list when is_list(list) -> Enum.map(list, &map_sheet_tab_ref/1)
          _ -> []
        end

      _ ->
        []
    end
  end

  defp maybe_retry_sheet_add_with_suffix(config, params, reason, original_error) do
    if truthy?(
         Map.get(params, :auto_suffix_on_conflict) || Map.get(params, "auto_suffix_on_conflict")
       ) and
         duplicate_tab_name_error?(reason) do
      title = read_stringish(params, [:title, "title"]) || "Sheet"
      retry_title = title <> " (2)"
      retry_params = put_provider_param(params, :title, retry_title)

      case invoke_intent(config, :sheet_add_tab, retry_params) do
        {:ok, payload} ->
          sheet_add_tab_success(payload, retry_params)

        {:error, _} ->
          original_error
      end
    else
      original_error
    end
  end

  defp duplicate_tab_name_error?(%{display_message: message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "already exists")

  defp duplicate_tab_name_error?(%{"display_message" => message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "already exists")

  defp duplicate_tab_name_error?(%{message: message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "already exists")

  defp duplicate_tab_name_error?(%{"message" => message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "already exists")

  defp duplicate_tab_name_error?(_), do: false

  defp sheet_add_tab_success(payload, params) when is_map(payload) and is_map(params) do
    tab = map_sheet_tab_ref(payload)

    record =
      build_spreadsheet_record(payload, params,
        content: nil,
        extra_attributes: %{
          "subtype" => "spreadsheet",
          "tab" => tab_to_map(tab)
        }
      )

    {:ok, %{status: "created", record: record}}
  end

  defp map_cell_range(payload, params) when is_map(payload) and is_map(params) do
    source = read_any(payload, [:range, "range"]) || payload
    requested_range = read_stringish(params, [:range, "range"])

    %CellRange{
      a1:
        requested_range ||
          read_stringish(source, [:a1, "a1", :updated_range, "updated_range", :range, "range"]) ||
          "Sheet1",
      major_dimension:
        read_stringish(source, [
          :major_dimension,
          "major_dimension",
          :majorDimension,
          "majorDimension"
        ]) ||
          "ROWS"
    }
  end

  defp map_cell_range(_, _), do: %CellRange{a1: "Sheet1!A1"}

  defp map_cell_matrix(payload) when is_map(payload) do
    values = read_list(payload, [:values, "values"], [])

    values =
      if values == [] do
        payload
        |> read_any([:value_range, "value_range", :valueRange, "valueRange"])
        |> nested_values()
      else
        values
      end

    values =
      if values == [] do
        payload
        |> read_any([:result, "result", :data, "data"])
        |> nested_value_range_values()
      else
        values
      end

    %CellMatrix{values: values}
  end

  defp map_cell_matrix(_), do: %CellMatrix{values: []}

  defp nested_value_range_values(map) when is_map(map) do
    map
    |> read_any([:value_range, "value_range", :valueRange, "valueRange"])
    |> nested_values()
  end

  defp nested_value_range_values(_), do: []

  defp nested_values(map) when is_map(map), do: read_list(map, [:values, "values"], [])
  defp nested_values(_), do: []

  defp ensure_sheet_get_default_range(params) when is_map(params) do
    range = read_stringish(params, [:range, "range"])

    if is_binary(range) and String.trim(range) != "" do
      params
    else
      put_provider_param(params, :range, "Sheet1")
    end
  end

  defp build_spreadsheet_record(payload, params, opts)
       when is_map(payload) and is_map(params) and is_list(opts) do
    spreadsheet = map_spreadsheet_ref(payload, params)

    content = Keyword.get(opts, :content)
    extra_attributes = Keyword.get(opts, :extra_attributes, %{})

    %Record{
      id: spreadsheet.id,
      kind: :spreadsheet,
      content: content,
      name: spreadsheet.title,
      url:
        read_stringish(payload, [
          :spreadsheet_url,
          "spreadsheet_url",
          :spreadsheetUrl,
          "spreadsheetUrl"
        ]),
      lifecycle_state: :active,
      attributes:
        %{}
        |> maybe_put_attr("provider", spreadsheet.provider)
        |> maybe_put_attr("revision", spreadsheet.revision)
        |> Map.merge(extra_attributes),
      raw: payload
    }
  end

  defp tab_to_map(%SheetTabRef{} = tab) do
    %{"sheet_id" => tab.sheet_id, "title" => tab.title, "index" => tab.index}
  end

  defp mutation_to_map(%SheetMutationResult{} = result) do
    %{
      "spreadsheet_id" => result.spreadsheet_id,
      "updated_range" => result.updated_range,
      "updated_rows" => result.updated_rows,
      "updated_columns" => result.updated_columns,
      "updated_cells" => result.updated_cells,
      "revision" => result.revision,
      "metadata" => result.metadata
    }
  end

  defp map_sheet_mutation_result(payload) when is_map(payload) do
    source = read_any(payload, [:result, "result", :updates, "updates"]) || payload

    matrix =
      %CellMatrix{values: read_list(source, [:values, "values"], [])}

    %SheetMutationResult{
      spreadsheet_id:
        read_stringish(source, [
          :spreadsheet_id,
          "spreadsheet_id",
          :spreadsheetId,
          "spreadsheetId"
        ]),
      updated_range:
        read_stringish(source, [:updated_range, "updated_range", :updatedRange, "updatedRange"]),
      updated_rows:
        read_integer(source, [:updated_rows, "updated_rows", :updatedRows, "updatedRows"]),
      updated_columns:
        read_integer(source, [
          :updated_columns,
          "updated_columns",
          :updatedColumns,
          "updatedColumns"
        ]),
      updated_cells:
        read_integer(source, [:updated_cells, "updated_cells", :updatedCells, "updatedCells"]),
      revision: read_stringish(source, [:revision, "revision", :etag, "etag"]),
      metadata: %{"matrix" => matrix.values}
    }
  end

  defp map_sheet_mutation_result(_), do: %SheetMutationResult{}

  defp maybe_put_attr(attrs, _key, nil), do: attrs
  defp maybe_put_attr(attrs, key, value), do: Map.put(attrs, key, value)

  defp resolve_downloaded_file_id(content_payload, params) do
    read_stringish(content_payload, [:file_id, "file_id"]) ||
      read_stringish(params, [:file_id, "file_id"]) ||
      read_stringish(params, [:document_id, "document_id"])
  end

  defp extract_downloaded_content(content_payload) do
    declared_encoding = read_stringish(content_payload, [:encoding, "encoding"])
    raw_content = read_any(content_payload, [:content, "content"])

    if declared_encoding == "rows" do
      case raw_content do
        rows when is_list(rows) -> {rows, "rows"}
        _ -> {[], "rows"}
      end
    else
      text_content = read_stringish(content_payload, [:content, "content"])
      base64_content = read_stringish(content_payload, [:content_base64, "content_base64"])

      cond do
        is_binary(text_content) -> {text_content, "utf-8"}
        is_binary(base64_content) -> {base64_content, "base64"}
        true -> {nil, nil}
      end
    end
  end

  defp build_downloaded_record(file_id, content_payload, payload) do
    mime_type = read_stringish(content_payload, [:mime_type, "mime_type"])
    size = read_integer(content_payload, [:size, "size"])
    {content, encoding} = extract_downloaded_content(content_payload)

    %Record{
      id: file_id,
      kind: :file,
      content: content,
      mime_type: mime_type,
      size: size,
      lifecycle_state: :active,
      attributes:
        %{}
        |> maybe_put_attr("encoding", encoding)
        |> maybe_put_attr("mime_type", mime_type),
      raw: payload
    }
  end

  defp map_file_page(payload, config, params) when is_map(payload) and is_map(params) do
    files = read_list(payload, [:files, "files"], []) |> Enum.filter(&is_map/1)

    {:ok, build_item_record_page(files, config, params, payload)}
  end

  defp build_item_record_page(files, config, params, payload)
       when is_list(files) and is_map(params) and is_map(payload) do
    next_cursor = read_stringish(payload, [:next_page_token, "next_page_token"])
    page_size = map_get_integer(params, [:page_size, "page_size"])

    %RecordPage{
      resource_type: :item,
      records: Enum.map(files, &map_file_record(&1, config, params)),
      pagination: %{
        cursor: next_cursor,
        has_more?: is_binary(next_cursor) and next_cursor != "",
        page_size: page_size,
        pages_loaded: 1,
        truncated?: false
      },
      stats: %{scanned: length(files), returned: length(files)},
      filters: map_get_map(params, [:filters, "filters"]),
      metadata: %{}
    }
  end

  @impl true
  def capability_snapshot(config) when is_map(config) do
    {resolved, unsupported} = resolve_capabilities(config.provider)

    supports_move? =
      config.provider == "google_drive" and resolved[:update_item] == @drive_update and
        action_supports_input?(config.provider, %{id: @drive_update}, :destination_id)

    {:ok,
     %{
       required: DataSourceBridge.required_capabilities(),
       resolved: if(supports_move?, do: Map.put(resolved, :move_item, true), else: resolved),
       unsupported: unsupported,
       labels: DataSourceBridge.capability_meta()
     }}
  end

  defp resolve_capabilities(provider) do
    DataSourceBridge.required_capabilities()
    |> Enum.reduce({%{}, [], %{}}, fn capability, {acc_resolved, acc_unsupported, cache} ->
      case resolve_capability_ref(provider, capability, cache) do
        {{:ok, ref}, cache} -> {Map.put(acc_resolved, capability, ref), acc_unsupported, cache}
        {_, cache} -> {acc_resolved, [capability | acc_unsupported], cache}
      end
    end)
    |> then(fn {resolved, unsupported, _cache} -> {resolved, Enum.reverse(unsupported)} end)
  end

  defp resolve_capability_ref(provider, :watch_changes_webhook, cache) do
    with {{:ok, tools}, cache} <- provider_tools_cached(provider, :watch_changes_webhook, cache) do
      case find_webhook_watch_trigger(tools) do
        nil -> {{:error, :unsupported}, cache}
        trigger -> {{:ok, trigger.id}, cache}
      end
    end
  end

  defp resolve_capability_ref(provider, :receive_change_webhook, cache) do
    with {{:ok, tools}, cache} <- provider_tools_cached(provider, :receive_change_webhook, cache) do
      case find_webhook_watch_trigger(tools) do
        nil -> {{:error, :unsupported}, cache}
        trigger -> {{:ok, trigger.id}, cache}
      end
    end
  end

  defp resolve_capability_ref(provider, capability, cache) do
    with {{:ok, tools}, cache} <- provider_tools_cached(provider, capability, cache) do
      case resolve_action_spec(tools, capability, provider) do
        {:ok, action} -> {{:ok, capability_ref(action)}, cache}
        _ -> {{:error, :unsupported}, cache}
      end
    end
  end

  defp capability_ref(true), do: true
  defp capability_ref(%{id: id}), do: id

  defp provider_tools_cached(provider, capability, cache) when is_map(cache) do
    connector_provider =
      ProviderCatalog.connector_provider_for_capability(to_string(provider), capability)

    cache_key = {connector_provider, provider_tools_kind(capability)}

    case Map.fetch(cache, cache_key) do
      {:ok, result} ->
        {result, cache}

      :error ->
        result = provider_tools(provider, capability)
        {result, Map.put(cache, cache_key, result)}
    end
  end

  defp provider_tools_kind(capability)
       when capability in [:watch_changes_webhook, :receive_change_webhook],
       do: :trigger

  defp provider_tools_kind(_capability), do: :action

  @impl true
  def download_resource(config, resource, params)
      when is_map(config) and is_map(resource) and is_map(params),
      do: {:error, :unsupported}

  @impl true
  def setup_listener(config, params) when is_map(config) and is_map(params),
    do: watch_changes(config, params)

  @impl true
  def teardown_listener(config, params) when is_map(config) and is_map(params),
    do: unwatch_changes(config, params)

  @impl true
  def watch_changes(config, params) when is_map(config) and is_map(params) do
    mechanism = map_get_string(params, [:mechanism, "mechanism"]) || "webhook"

    with :ok <- ensure_supported_watch_mechanism(mechanism),
         {:ok, trigger} <- resolve_watch_trigger(config.provider, mechanism) do
      {:ok,
       %{
         mechanism: mechanism,
         trigger_id: trigger.id,
         provider: config.provider,
         status: "watch_ready"
       }}
    end
  end

  @impl true
  def unwatch_changes(config, _params) when is_map(config),
    do: :ok

  @impl true
  def watch_item(config, params) when is_map(config) and is_map(params) do
    with {:ok, address} <- require_watch_address(params),
         {:ok, channel_id} <- watch_channel_id(params) do
      ensure_config_watch_channel(config, params, address, channel_id)
    end
  end

  defp ensure_config_watch_channel(config, params, address, channel_id) do
    config_watch_params = config_watch_params(config, params, address, channel_id)

    if force_new_watch_channel?(params) do
      create_config_watch_channel(config, config_watch_params)
    else
      resolve_or_create_config_watch_channel(config, config_watch_params)
    end
  end

  defp resolve_or_create_config_watch_channel(config, config_watch_params) do
    case resolve_existing_config_watch_channel(config) do
      {:ok, watch_channel} ->
        {:ok, watch_channel_result(config, watch_channel)}

      {:error, :watch_channel_not_found} ->
        create_config_watch_channel(config, config_watch_params)

      {:error, _reason} ->
        create_config_watch_channel(config, config_watch_params)
    end
  end

  defp force_new_watch_channel?(params) do
    read_any(params, [:force_new_watch_channel, "force_new_watch_channel"]) == true
  end

  defp create_config_watch_channel(config, params) do
    watch_params =
      params
      |> Map.put(:address, Map.fetch!(params, :address))
      |> Map.put(:channel_id, Map.fetch!(params, :channel_id))

    with {:ok, payload} <- invoke_intent(config, :watch_collection, watch_params),
         result =
           normalize_watch_collection_result(payload, config, params, params.channel_id, nil),
         {:ok, _watch_channel} <- persist_watch_channel(config, params, result, "collection") do
      {:ok, result}
    end
  end

  defp config_watch_params(config, _params, address, channel_id) do
    %{
      address: address,
      channel_id: channel_id,
      expiration_ms:
        DateTime.utc_now()
        |> DateTime.add(30 * 24 * 60 * 60, :second)
        |> DateTime.to_unix(:millisecond),
      kind: "collection",
      target_source: config_watch_target_source(config),
      target_provider_id: config_watch_target_provider_id()
    }
  end

  defp resolve_existing_config_watch_channel(config) do
    request = %{
      provider: to_string(config.provider),
      config_id: Map.get(config, :id),
      target_source: config_watch_target_source(config),
      target_provider_id: config_watch_target_provider_id()
    }

    event = Event.new(request, :engine, opts: [action: :resolve_data_source_watch_channel])

    case node_router_module().dispatch(event).response do
      {:ok, watch_channel} -> {:ok, watch_channel}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp watch_channel_result(config, watch_channel) do
    %{
      status: "watched",
      provider: to_string(config.provider),
      channel_id: read_stringish(watch_channel, [:channel_id, "channel_id"]),
      resource_id: read_stringish(watch_channel, [:resource_id, "resource_id"]),
      checkpoint: read_stringish(watch_channel, [:checkpoint, "checkpoint"]),
      file_id: config_watch_target_provider_id(),
      collection_id: nil,
      raw: %{}
    }
  end

  defp config_watch_target_source(config),
    do:
      Enum.join(["data_source", to_string(config.provider), to_string(Map.get(config, :id))], "/")

  defp config_watch_target_provider_id, do: "changes"

  defp persist_watch_channel(config, params, result, default_kind) when is_map(result) do
    request = watch_channel_upsert_request(config, params, result, default_kind)
    event = Event.new(request, :engine, opts: [action: :upsert_data_source_watch_channel])

    case node_router_module().dispatch(event).response do
      {:ok, _watch_channel} = ok -> ok
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp watch_channel_upsert_request(config, params, result, default_kind) do
    %{
      config_id: Map.get(config, :id),
      provider: to_string(config.provider),
      target_source:
        read_stringish(params, [:target_source, "target_source", :source, "source"]) ||
          external_target_source(config, params),
      target_provider_id:
        read_stringish(params, [
          :target_provider_id,
          "target_provider_id",
          :file_id,
          "file_id",
          :collection_id,
          "collection_id"
        ]),
      target_kind: watch_channel_target_kind(params, default_kind),
      channel_id: read_stringish(result, [:channel_id, "channel_id"]),
      resource_id: read_stringish(result, [:resource_id, "resource_id"]),
      resource_uri: read_stringish(result, [:resource_uri, "resource_uri"]),
      checkpoint: read_stringish(result, [:checkpoint, "checkpoint"]),
      expiration_at:
        read_any(result, [:expiration_at, "expiration_at", :expiration, "expiration"]),
      status: "active",
      metadata: Map.get(result, :metadata) || Map.get(result, "metadata") || %{}
    }
  end

  defp watch_channel_target_kind(params, default_kind) do
    case read_stringish(params, [:kind, "kind"]) do
      kind when kind in ["folder", "collection"] -> "collection"
      kind when is_binary(kind) -> kind
      _ -> default_kind
    end
  end

  defp external_target_source(config, params) do
    provider_id =
      read_stringish(params, [
        :target_provider_id,
        "target_provider_id",
        :file_id,
        "file_id",
        :collection_id,
        "collection_id"
      ])

    if is_binary(provider_id) do
      Enum.join(
        ["data_source", to_string(config.provider), to_string(Map.get(config, :id)), provider_id],
        "/"
      )
    end
  end

  @impl true
  def unwatch_item(config, params) when is_map(config) and is_map(params) do
    with {:ok, watch_channel} <- resolve_unwatch_channel(config, params),
         {:ok, channel_id} <- require_stringish(watch_channel, [:channel_id, "channel_id"]),
         {:ok, resource_id} <- require_stringish(watch_channel, [:resource_id, "resource_id"]),
         {:ok, payload} <-
           invoke_intent(config, :unwatch_item, %{
             channel_id: channel_id,
             resource_id: resource_id
           }),
         {:ok, _watch_channel} <- mark_watch_channel_stopped(watch_channel) do
      {:ok,
       %{status: "unwatched", channel_id: channel_id, resource_id: resource_id, result: payload}}
    end
  end

  defp resolve_unwatch_channel(config, params) do
    channel_id = read_stringish(params, [:channel_id, "channel_id"])
    resource_id = read_stringish(params, [:resource_id, "resource_id"])

    if is_binary(channel_id) and is_binary(resource_id) do
      {:ok, %{channel_id: channel_id, resource_id: resource_id}}
    else
      request = %{
        provider: to_string(config.provider),
        config_id: Map.get(config, :id),
        target_source:
          read_stringish(params, [:target_source, "target_source", :source, "source"])
      }

      event = Event.new(request, :engine, opts: [action: :resolve_data_source_watch_channel])

      case node_router_module().dispatch(event).response do
        {:ok, watch_channel} -> {:ok, watch_channel}
        {:error, reason} -> {:error, reason}
        other -> {:error, other}
      end
    end
  end

  defp mark_watch_channel_stopped(%{id: id}) do
    event =
      Event.new(%{watch_channel_id: id}, :engine,
        opts: [action: :mark_data_source_watch_channel_stopped]
      )

    case node_router_module().dispatch(event).response do
      {:ok, _watch_channel} = ok -> ok
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp mark_watch_channel_stopped(_watch_channel), do: {:ok, nil}

  @doc """
  Handles an incoming data source webhook delivery.

  The `payload` is expected to include request metadata used by provider-specific
  trigger handlers (headers, query params, and raw body). Returns `{:ok,
  %{accepted: true}}` when the webhook is normalized and dispatched.
  """
  @impl true
  def handle_webhook(config, payload) when is_map(config) and is_map(payload) do
    with {:ok, trigger} <- resolve_webhook_trigger(config.provider),
         {:ok, delivery} <- normalize_webhook_delivery(trigger, payload),
         {:ok, delivery_map} <- delivery_to_map(delivery),
         {:ok, job} <- enqueue_webhook_job(config, payload, trigger, delivery_map) do
      {:ok, %{accepted: true, job_id: job.id}}
    else
      {:ignore, :sync_notification} ->
        Logger.info(
          "data source webhook sync notification acknowledged without ingestion " <>
            "provider=#{inspect(config.provider)} config_id=#{inspect(Map.get(config, :id))}"
        )

        {:ok, %{accepted: true, ignored: true, reason: :sync}}

      other ->
        other
    end
  end

  @doc false
  @spec process_verified_webhook_job(map()) :: :ok | {:error, term()} | {:cancel, term()}
  def process_verified_webhook_job(args) when is_map(args) do
    with {:ok, config} <- fetch_webhook_config(args),
         {:ok, trigger} <- fetch_webhook_trigger(args),
         {:ok, payload} <- fetch_webhook_payload(args),
         {:ok, delivery_map} <- fetch_webhook_delivery(args),
         :ok <- process_webhook_delivery(config, payload, trigger, delivery_map) do
      :ok
    else
      {:cancel, _reason} = cancel -> cancel
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_webhook_job_args, other}}
    end
  end

  @impl true
  def channel_stats(config, params) when is_map(config) and is_map(params) do
    files_result = list_files(config, params)

    entries =
      case files_result do
        {:ok, %RecordPage{records: records}} -> Enum.map(records, & &1.raw)
        _ -> []
      end

    {base_stats, files_error} =
      case files_result do
        {:ok, _payload} ->
          {build_stats_from_resources(entries), nil}

        {:error, :unsupported} ->
          {%{files_count: nil, folders_count: nil, principals_count: nil, root_folders: nil}, nil}

        {:error, reason} ->
          Logger.warning("datasource list_files failed: #{inspect(reason)}")

          {%{files_count: nil, folders_count: nil, principals_count: nil, root_folders: nil},
           reason}
      end

    {principals_count, principals_error} = maybe_collect_principals_count(config, entries)

    stats = Map.put(base_stats, :principals_count, principals_count)
    stats = maybe_put_stats_error(stats, files_error || principals_error)
    {:ok, stats}
  end

  defp maybe_collect_principals_count(_config, []), do: {0, nil}

  defp maybe_collect_principals_count(config, entries) do
    limit = 25

    entries
    |> Enum.take(limit)
    |> Enum.reduce_while(MapSet.new(), &collect_file_principals(config, &1, &2))
    |> case do
      {nil, reason} -> {nil, reason}
      set -> {MapSet.size(set), nil}
    end
  end

  defp collect_file_principals(config, file, acc) do
    case read_stringish(file, ["id", :id, "file_id", :file_id]) do
      nil ->
        {:cont, acc}

      file_id ->
        case list_permissions(config, %{file_id: file_id}) do
          {:ok, %RecordPage{records: records}} ->
            principals =
              records
              |> Enum.map(& &1.raw)
              |> Enum.flat_map(&principal_keys/1)
              |> MapSet.new()

            {:cont, MapSet.union(acc, principals)}

          {:error, :unsupported} ->
            {:halt,
             {nil,
              %{code: :unsupported_capability, message: "Permissions listing is unsupported."}}}

          {:error, reason} ->
            Logger.warning(
              "datasource list_permissions failed for #{file_id}: #{inspect(reason)}"
            )

            {:halt, {nil, reason}}
        end
    end
  end

  defp maybe_put_stats_error(stats, nil), do: stats
  defp maybe_put_stats_error(stats, error), do: Map.put(stats, :_error, error)

  @impl true
  def oauth_authorize_url(config, params) when is_map(config) and is_map(params) do
    with {:ok, oauth_module} <- oauth_module_for(config.provider),
         {:ok, profile} <- oauth_profile_for(config.provider),
         {:ok, credential, redirect_uri} <- oauth_credential_and_redirect_uri(config, params) do
      opts = [
        client_id: credential.client_id,
        redirect_uri: redirect_uri,
        state: param_get(params, :state),
        response_type: param_get(params, :response_type),
        code_challenge: param_get(params, :code_challenge),
        code_challenge_method: param_get(params, :code_challenge_method),
        authorize_url: param_get(params, :authorize_url) || profile.authorize_url
      ]

      opts =
        if Map.get(config, :oauth_credentials) == :explicit do
          Keyword.put(opts, :scope, credential.scopes)
        else
          maybe_put_scope_opt(
            opts,
            oauth_scope_for_authorize(credential, params, config.provider)
          )
        end

      opts = maybe_put_provider_authorize_opts(opts, config.provider)

      safe_oauth_authorize_url(fn -> oauth_module.authorize_url(opts) end)
    end
  end

  @impl true
  def oauth_default_scopes(config) when is_map(config) do
    provider = Map.get(config, :provider) || Map.get(config, "provider")

    case provider_required_scopes(provider) do
      scopes when is_list(scopes) ->
        normalized =
          scopes
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        {:ok, normalized}

      _ ->
        {:ok, []}
    end
  end

  @impl true
  def oauth_token_endpoint(config) do
    with {:ok, profile} <- oauth_profile_for(config.provider),
         url when is_binary(url) and url != "" <- profile.token_url do
      {:ok, url}
    else
      _ -> {:error, :unsupported}
    end
  end

  # Explicit token operations must use Connect's generic transport. Dependency
  # helpers may substitute environment credentials or omit PKCE from the wire.
  @impl true
  def oauth_exchange_code(%{oauth_credentials: :explicit}, _params),
    do: {:error, :explicit_oauth_transport_required}

  def oauth_exchange_code(config, params) when is_map(config) and is_map(params) do
    with {:ok, oauth_module} <- oauth_module_for(config.provider),
         {:ok, profile} <- oauth_profile_for(config.provider),
         {:ok, credential, redirect_uri} <- oauth_credential_and_redirect_uri(config, params),
         {:ok, token} <-
           safe_oauth_invoke(fn ->
             oauth_module.exchange_code(param_get(params, :code),
               client_id: credential.client_id,
               client_secret: credential.client_secret,
               redirect_uri: redirect_uri,
               code_verifier: param_get(params, :code_verifier),
               token_url: param_get(params, :token_url) || profile.token_url
             )
           end) do
      {:ok, normalize_oauth_token(token)}
    end
  end

  @impl true
  def oauth_refresh_token(%{oauth_credentials: :explicit}, _params),
    do: {:error, :explicit_oauth_transport_required}

  def oauth_refresh_token(config, params) when is_map(config) and is_map(params) do
    with {:ok, oauth_module} <- oauth_module_for(config.provider),
         {:ok, profile} <- oauth_profile_for(config.provider),
         {:ok, credential, _redirect_uri} <- oauth_credential_and_redirect_uri(config, params),
         {:ok, token} <-
           safe_oauth_invoke(fn ->
             oauth_module.refresh_token(
               param_get(params, :refresh_token),
               maybe_put_scope_opt(
                 [
                   client_id: credential.client_id,
                   client_secret: credential.client_secret,
                   token_url: profile.token_url
                 ],
                 param_get(params, :scope)
               )
             )
           end) do
      {:ok, normalize_oauth_token(token)}
    end
  end

  defp oauth_credential_and_redirect_uri(%{oauth_credentials: :explicit}, params) do
    build_oauth_credential_result(
      param_get(params, :client_id),
      param_get(params, :client_secret),
      normalize_scope_input(param_get(params, :scope)),
      param_get(params, :redirect_uri),
      {:error, :invalid_oauth_request}
    )
  end

  defp oauth_credential_and_redirect_uri(config, params) do
    fallback_credential = oauth_credential_from_config(config)

    client_id = resolve_oauth_client_id(params, fallback_credential)
    client_secret = resolve_oauth_client_secret(params, fallback_credential)
    scopes = resolve_oauth_scopes(params, fallback_credential)
    redirect_uri = resolve_oauth_redirect_uri(params, config.provider)

    build_oauth_credential_result(
      client_id,
      client_secret,
      scopes,
      redirect_uri,
      fallback_credential
    )
  end

  defp oauth_credential_from_config(%{provider: provider} = config) do
    credential_id =
      config
      |> Map.get(:settings, %{})
      |> Map.get("connect", %{})
      |> Map.get("credential_id")

    case credential_id do
      id when is_binary(id) and id != "" ->
        case engine_fetch_credential(id) do
          {:ok, credential} -> {:ok, credential}
          {:error, :not_found} -> {:error, :not_found}
          _ -> {:error, :invalid_oauth_request}
        end

      _ ->
        Logger.debug(
          "oauth_credential_from_config missing credential_id for provider=#{provider}"
        )

        {:error, :missing_credential_id}
    end
  end

  defp oauth_credential_error({:error, reason}), do: {:error, reason}
  defp oauth_credential_error(_), do: {:error, :invalid_oauth_request}

  defp credential_field({:ok, credential}, key) when is_atom(key), do: Map.get(credential, key)
  defp credential_field(_, _), do: nil

  defp resolve_oauth_client_id(params, fallback_credential),
    do: param_get(params, :client_id) || credential_field(fallback_credential, :client_id)

  defp resolve_oauth_client_secret(params, fallback_credential),
    do: param_get(params, :client_secret) || credential_field(fallback_credential, :client_secret)

  defp resolve_oauth_scopes(params, fallback_credential) do
    case credential_field(fallback_credential, :scopes) do
      list when is_list(list) and list != [] -> list
      _ -> normalize_scope_input(param_get(params, :scope))
    end
  end

  defp resolve_oauth_redirect_uri(params, provider),
    do: param_get(params, :redirect_uri) || engine_oauth_redirect_uri_for(provider)

  defp normalize_scope_input(nil), do: []

  defp normalize_scope_input(scope) when is_binary(scope),
    do: Scopes.normalize(String.split(scope))

  defp normalize_scope_input(scope) when is_list(scope), do: Scopes.normalize(scope)
  defp normalize_scope_input(_scope), do: []

  defp build_oauth_credential_result(
         client_id,
         client_secret,
         scopes,
         redirect_uri,
         fallback_credential
       ) do
    if is_binary(client_id) and client_id != "" and is_binary(redirect_uri) and redirect_uri != "" do
      {:ok, %{client_id: client_id, client_secret: client_secret, scopes: scopes}, redirect_uri}
    else
      oauth_credential_error(fallback_credential)
    end
  end

  defp safe_oauth_invoke(fun) when is_function(fun, 0) do
    case fun.() do
      {:ok, _} = ok -> ok
      {:error, _} = error -> error
      other -> {:error, {:invalid_oauth_response, other}}
    end
  rescue
    error -> {:error, {:oauth_provider_exception, Exception.message(error)}}
  end

  defp safe_oauth_authorize_url(fun) when is_function(fun, 0) do
    case fun.() do
      url when is_binary(url) -> {:ok, url}
      {:ok, url} when is_binary(url) -> {:ok, url}
      {:error, _} = error -> error
      other -> {:error, {:invalid_oauth_response, other}}
    end
  rescue
    error -> {:error, {:oauth_provider_exception, Exception.message(error)}}
  end

  defp param_get(params, key) when is_map(params),
    do: Map.get(params, key) || Map.get(params, Atom.to_string(key))

  @impl true
  def build_runtime_specs(_config), do: {:ok, {nil, []}}

  @impl true
  def to_internal(_payload, _config), do: {:error, :unsupported}

  defp runtime_ctx(%{provider: provider, id: id} = config) do
    with {:ok, credential_id_filter, missing_credential_id?} <-
           credential_id_filter_from_config(config) do
      resolve_runtime_ctx(provider, id, credential_id_filter, missing_credential_id?)
    end
  end

  defp resolve_runtime_ctx(provider, id, credential_id_filter, missing_credential_id?) do
    with %{credential_id: credential_id} = grant <-
           engine_get_active_grant(%{
             credential_id: credential_id_filter,
             provider: provider,
             resource_type: "data_source",
             resource_id: id,
             owner_type: "org",
             owner_id: nil
           }),
         {:ok, credential} <- engine_fetch_credential(credential_id),
         {:ok, grant} <- maybe_refresh_grant_access_token(grant, credential) do
      {:ok,
       %{
         connection: RuntimeMapper.to_connection(grant),
         lease: RuntimeMapper.to_credential_lease(grant, credential),
         grant: grant,
         credential: credential
       }}
    else
      nil ->
        if missing_credential_id? do
          {:error, :missing_credential_id}
        else
          {:error, :missing_active_grant}
        end

      {:error, :not_found} ->
        {:error, :credential_not_found}
    end
  end

  defp credential_id_filter_from_config(%{provider: provider, id: config_id} = config) do
    credential_id =
      config
      |> settings_from_config(config_id)
      |> credential_id_from_settings()

    case credential_id do
      id when is_integer(id) ->
        {:ok, id, false}

      id when is_binary(id) and id != "" ->
        {:ok, id, false}

      _ ->
        log_missing_credential_id(provider, config_id)
        {:ok, nil, true}
    end
  end

  defp settings_from_config(config, config_id) do
    case read_any(config, [:settings, "settings"]) do
      map when is_map(map) and map != %{} -> map
      _ -> settings_from_persisted_config(config_id)
    end
  end

  defp settings_from_persisted_config(config_id) do
    case Repo.get(ChannelConfig, config_id) do
      %ChannelConfig{settings: persisted_settings} when is_map(persisted_settings) ->
        persisted_settings

      _ ->
        %{}
    end
  end

  defp credential_id_from_settings(settings) when is_map(settings) do
    settings
    |> read_any(["connect", :connect])
    |> case do
      connect when is_map(connect) -> read_any(connect, ["credential_id", :credential_id])
      _ -> nil
    end
  end

  defp log_missing_credential_id(provider, config_id) do
    Logger.debug(
      "runtime_ctx missing credential_id for provider=#{provider} config_id=#{config_id}"
    )
  end

  defp oauth_module_for(provider), do: ProviderCatalog.oauth_module(to_string(provider))

  defp oauth_profile_for(provider) do
    with {:ok, integration} <- integration_module_for(provider),
         {:ok, auth_profiles} <- Jido.Connect.auth_profiles(integration),
         profile when not is_nil(profile) <- Enum.find(auth_profiles, &(&1.kind == :oauth2)) do
      {:ok, profile}
    else
      {:error, reason} = error ->
        maybe_resolve_oauth_profile_from_catalog(provider, reason, error)

      nil ->
        {:error, :unsupported}
    end
  end

  defp maybe_resolve_oauth_profile_from_catalog(provider, reason, original_error) do
    if unknown_integration_error?(reason) do
      with {:ok, integration} <- integration_module_from_catalog(to_string(provider)),
           {:ok, auth_profiles} <- Jido.Connect.auth_profiles(integration),
           profile when not is_nil(profile) <- Enum.find(auth_profiles, &(&1.kind == :oauth2)) do
        {:ok, profile}
      else
        nil -> {:error, :unsupported}
        {:error, _} = error -> error
      end
    else
      original_error
    end
  end

  defp unknown_integration_error?(%{reason: :unknown_integration}), do: true
  defp unknown_integration_error?(_), do: false

  defp integration_module_for(provider) do
    provider = to_string(provider)

    with {:error, _} <- integration_module_from_config(provider) do
      integration_module_from_catalog(provider)
    end
  end

  defp integration_module_from_config(provider) when is_binary(provider) do
    with {:ok, cfg} <- provider_cfg(provider),
         integration when is_atom(integration) <- Map.get(cfg, :integration) do
      {:ok, integration}
    else
      _ -> {:error, :unsupported}
    end
  end

  defp integration_module_from_catalog(provider) when is_binary(provider) do
    provider_key = Bridge.provider_to_bridge_key(provider)
    module = catalog_discover_module()

    with true <- module_supports?(module, :discover, 0) || {:error, :unsupported},
         entries when is_list(entries) <- module.discover(),
         %{module: integration} when is_atom(integration) <-
           Enum.find(entries, fn entry -> Map.get(entry, :id) == provider_key end) do
      {:ok, integration}
    else
      _ -> {:error, :unsupported}
    end
  rescue
    _ -> {:error, :unsupported}
  end

  defp catalog_discover_module do
    module = catalog_module()
    if module_supports?(module, :discover, 0), do: module, else: Jido.Connect.Catalog
  end

  defp normalize_oauth_token(token) when is_map(token) do
    %{
      access_token: param_get(token, :access_token),
      refresh_token: param_get(token, :refresh_token),
      expires_at: param_get(token, :expires_at),
      scopes: param_get(token, :scope) || []
    }
  end

  defp maybe_put_scope_opt(opts, scope) when is_list(opts) do
    case oauth_scope_opt(scope) do
      nil -> opts
      scopes -> Keyword.put(opts, :scope, scopes)
    end
  end

  defp oauth_scope_opt(nil), do: nil

  defp oauth_scope_opt(scope) when is_list(scope) do
    normalized = Scopes.normalize(scope)
    if normalized == [], do: nil, else: normalized
  end

  defp oauth_scope_opt(scope) when is_binary(scope) do
    scope
    |> String.split()
    |> Scopes.normalize()
    |> oauth_scope_opt()
  end

  defp oauth_scope_for_authorize(credential, params, provider) do
    credential_scopes =
      credential
      |> Map.get(:scopes, [])
      |> oauth_scope_opt()

    requested_scope = Map.get(params, "scope") |> oauth_scope_opt()

    credential_scopes || requested_scope || provider_required_scopes(provider)
  end

  defp maybe_put_provider_authorize_opts(opts, "google_drive") do
    opts
    |> Keyword.put_new(:access_type, "offline")
    |> Keyword.put_new(:prompt, "consent")
  end

  defp maybe_put_provider_authorize_opts(opts, _provider), do: opts

  defp provider_cfg(provider) do
    key = Bridge.provider_to_bridge_key(to_string(provider))

    case get_in(Application.get_env(:zaq, :channels, %{}), [key]) do
      %{integration: _} = cfg -> {:ok, cfg}
      _ -> {:error, {:provider_not_configured, provider}}
    end
  end

  defp provider_tools(provider, capability) do
    connector_provider =
      case capability do
        nil -> Bridge.provider_to_bridge_key(to_string(provider))
        cap -> ProviderCatalog.connector_provider_for_capability(to_string(provider), cap)
      end

    module = catalog_module()

    tool_type =
      if capability in [:watch_changes_webhook, :receive_change_webhook], do: nil, else: :action

    tool_opts = [provider: connector_provider] ++ if(tool_type, do: [type: tool_type], else: [])

    with true <- module_supports?(module, :tools, 1) || {:error, :unsupported},
         tools <- module.tools(tool_opts) do
      finalize_provider_tools(tools, connector_provider)
    end
  rescue
    _ -> {:error, :unsupported}
  end

  defp finalize_provider_tools({:error, _} = error, _provider_key), do: error

  defp finalize_provider_tools(tools, provider_key) do
    tools
    |> List.wrap()
    |> Enum.filter(fn tool ->
      to_string(map_get_atom(tool, [:provider, "provider"])) == to_string(provider_key)
    end)
    |> case do
      [] -> {:error, :unsupported}
      list -> {:ok, list}
    end
  end

  defp invoke_intent(config, intent, params) when is_map(config) and is_map(params) do
    with {:ok, runtime} <- runtime_ctx(config),
         {:ok, action} <- resolve_action(config.provider, intent, params) do
      runtime = normalize_runtime_profile(runtime, action)
      normalized_params = FieldNormalization.normalize_all(config.provider, action.id, params)

      opts = [
        context: %{
          tenant_id: "zaq",
          actor: %{},
          connection: runtime.connection,
          claims: %{},
          metadata: %{}
        },
        credential_lease: runtime.lease
      ]

      case call_provider_tool(action, normalized_params, opts, config.provider) do
        {:ok, payload} -> {:ok, payload}
        {:error, reason} -> {:error, sanitize_error(action.id, reason)}
      end
    end
  end

  defp resolve_action(provider, :update_item, %{"destination_id" => _}) do
    with {:ok, %{id: @drive_update} = action} <- resolve_action(provider, :update_item),
         true <- action_supports_input?(provider, action, :destination_id) do
      {:ok, action}
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported}
    end
  end

  defp resolve_action(provider, capability, params)
       when capability in [:download_items, :create_item] and is_map(params) do
    with {:ok, tools} <- provider_tools(provider, capability) do
      resolve_action_spec(tools, capability, provider, params)
    end
  end

  defp resolve_action(provider, capability, _params), do: resolve_action(provider, capability)

  defp call_provider_tool(action, params, opts, provider)
       when is_map(action) and is_map(params) do
    module = catalog_module()

    with true <- module_supports?(module, :call_tool, 3) || {:error, :unsupported} do
      provider_ref =
        map_get_atom(action, [:provider, "provider"]) ||
          Bridge.provider_to_bridge_key(to_string(provider))

      module.call_tool({provider_ref, action.id}, params, opts)
    end
  end

  @max_folder_pages 20
  @max_folder_depth 16

  @impl true
  def resolve_folder(%{provider: "google_drive", id: id}, path, context) do
    segments = path |> String.trim_leading("/") |> String.split("/", parts: @max_folder_depth + 1)

    if length(segments) > @max_folder_depth,
      do: {:error, :invalid_destination_path},
      else: drive_folder_path(segments, %{"config_id" => id, "path" => "/"}, context)
  end

  def resolve_folder(_config, _path, _context), do: {:error, :unsupported}

  defp drive_folder_path([], %{"path" => id}, _context), do: {:ok, id}

  defp drive_folder_path([name | rest], params, context) do
    with {:ok, id} <- drive_folder_id(params, name, context, MapSet.new(), nil) do
      drive_folder_path(rest, %{params | "path" => id}, context)
    end
  end

  defp drive_folder_id(params, name, context, seen, candidate) do
    with {:ok, page} <- DataSourceBridge.list_files("google_drive", params, context) do
      ids = for %Record{kind: :folder, name: ^name, id: id} <- page.records, do: id

      case Enum.uniq(Enum.reject([candidate | ids], &is_nil/1)) do
        [] -> next_drive_page(page.pagination, params, name, context, seen, nil)
        [id] -> next_drive_page(page.pagination, params, name, context, seen, id)
        _ -> {:error, :ambiguous_destination}
      end
    end
  end

  defp next_drive_page(pagination, params, name, context, seen, candidate) do
    case pagination do
      %{truncated?: true} ->
        {:error, :incomplete_destination_listing}

      %{has_more?: false, cursor: nil} ->
        if candidate, do: {:ok, candidate}, else: {:error, :destination_not_found}

      %{has_more?: true, cursor: cursor} when is_binary(cursor) and cursor != "" ->
        if MapSet.member?(seen, cursor) or MapSet.size(seen) + 1 >= @max_folder_pages do
          {:error, :incomplete_destination_listing}
        else
          drive_folder_id(
            Map.put(params, "page_token", cursor),
            name,
            context,
            MapSet.put(seen, cursor),
            candidate
          )
        end

      _ ->
        {:error, :incomplete_destination_listing}
    end
  end

  defp scope_search(params, %{provider: "google_drive"}) do
    case param_get(params, :filters) do
      filters when is_map(filters) ->
        scope = build_provider_list_query(Map.put(filters, :include_shared, false))

        query =
          FieldNormalization.normalize(
            "google_drive",
            "google.drive.files.list",
            :query,
            param_get(params, :query)
          )

        put_provider_param(params, :query, "(#{query}) and (#{scope})")

      _ ->
        params
    end
  end

  defp scope_search(params, _), do: params

  defp validate_drive_scope(%{provider: "google_drive"} = config, params) do
    if param_get(params, :scope_id) in [nil, to_string(config.id)],
      do: :ok,
      else: {:error, :invalid_source_scope}
  end

  defp validate_drive_scope(_, _), do: :ok

  defp resolve_list_path(%{provider: "google_drive"} = config, params) do
    with :ok <- validate_drive_scope(config, params) do
      apply_drive_path(read_any(params, [:path, "path"]), params)
    end
  end

  defp resolve_list_path(_config, params), do: {:ok, params}

  defp apply_drive_path(nil, params), do: {:ok, params}

  defp apply_drive_path(path, params) do
    if is_binary(path) and String.trim(path) != "" do
      filters = map_get_map(params, [:filters, "filters"])

      with {:ok, filters} <- drive_path_filters(path, filters) do
        {:ok, params |> Map.delete(:filters) |> Map.put("filters", filters)}
      end
    else
      {:error, :invalid_list_path}
    end
  end

  defp drive_path_filters("/", filters) do
    parent = map_get_string(filters, [:parent, "parent"])

    if is_binary(parent) and String.trim(parent) != "" do
      {:ok, filters}
    else
      {:ok, Map.put(filters, :parent, ProviderCatalog.root_folder_default("google_drive"))}
    end
  end

  defp drive_path_filters(path, filters) do
    case map_get_string(filters, [:parent, "parent"]) do
      parent when parent in [nil, "", path] ->
        {:ok, Map.merge(filters, %{parent: path, include_shared: false})}

      _ ->
        {:error, :conflicting_list_parent}
    end
  end

  # Temporary helper until jido_connect provides a generic filter compiler.
  # Accepts ZAQ-level `filters` and compiles provider-side list query params.
  defp maybe_apply_standard_list_filters(params) when is_map(params) do
    case Map.get(params, "filters") || Map.get(params, :filters) do
      filters when is_map(filters) ->
        query = build_provider_list_query(filters)
        all_drives? = normalized_boolean(filters, [:all_drives, "all_drives"], true)

        params
        |> put_provider_param(:query, query)
        |> put_provider_param(:supports_all_drives, all_drives?)
        |> put_provider_param(:include_items_from_all_drives, all_drives?)

      _ ->
        params
    end
  end

  defp put_provider_param(params, key, value) do
    string_key = Atom.to_string(key)
    input_key = if Map.has_key?(params, string_key), do: string_key, else: key
    Map.put(params, input_key, value)
  end

  defp map_file_record(raw, config \\ nil, params \\ %{}) when is_map(raw) do
    id = fetch_required_string!(raw, ["id", :id, "file_id", :file_id], "file")
    parent_ids = read_parent_ids(raw)
    permissions = map_embedded_permissions(raw)
    kind = infer_item_kind(raw)
    mime_type = read_stringish(raw, ["mimeType", :mimeType, "mime_type", :mime_type])
    {content, encoding} = extract_metadata_content(raw)

    %Record{
      id: id,
      kind: kind,
      content: content,
      name: read_stringish(raw, ["name", :name, "title", :title]),
      parent_id: List.first(parent_ids),
      parent_ids: parent_ids,
      mime_type: mime_type,
      path: read_stringish(raw, ["path", :path]),
      url: read_stringish(raw, ["web_view_link", :web_view_link, "web_url", :web_url]),
      size: read_integer(raw, ["size", :size]),
      description: read_stringish(raw, ["description", :description]),
      owners: read_owners(raw),
      icon: read_stringish(raw, ["icon_link", :icon_link, "icon", :icon]),
      created_at: read_datetime(raw, ["created_time", :created_time, "created_at", :created_at]),
      modified_at:
        read_datetime(raw, ["modified_time", :modified_time, "modified_at", :modified_at]),
      change_type: nil,
      lifecycle_state: :active,
      deleted_at: nil,
      permissions: permissions,
      materialization_handle:
        materialization_handle(config, params, id, kind, content, mime_type),
      attributes: %{} |> maybe_put_attr("encoding", encoding),
      raw: raw
    }
  end

  defp extract_metadata_content(raw) when is_map(raw) do
    declared_encoding = read_stringish(raw, ["encoding", :encoding])
    content = read_any(raw, ["content", :content])
    base64_content = read_stringish(raw, ["content_base64", :content_base64])

    cond do
      not is_nil(content) -> {content, declared_encoding}
      is_binary(base64_content) -> {base64_content, "base64"}
      true -> {nil, nil}
    end
  end

  defp materialization_handle(config, params, file_id, :file, nil, mime_type)
       when is_map(params) do
    provider = config && Map.get(config, :provider)

    if is_nil(provider) do
      nil
    else
      attrs =
        %{}
        |> maybe_put_attr(
          "config_id",
          Map.get(params, "config_id") || Map.get(params, :config_id) || Map.get(config, :id)
        )
        |> maybe_put_attr("document_mime_type", mime_type)

      case DataSourceDocument.issue(provider, file_id, attrs) do
        {:ok, handle} -> handle
        {:error, _reason} -> nil
      end
    end
  end

  defp materialization_handle(_config, _params, _file_id, _kind, _content, _mime_type), do: nil

  defp map_permission_record(raw) when is_map(raw) do
    id = fetch_required_string!(raw, ["id", :id, "permission_id", :permission_id], "permission")

    %Record{
      id: id,
      kind: :permission,
      name:
        read_stringish(raw, [
          "displayName",
          :displayName,
          "display_name",
          :display_name,
          "emailAddress",
          :emailAddress,
          "email_address",
          :email_address
        ]),
      parent_id: nil,
      parent_ids: [],
      mime_type: nil,
      path: nil,
      url: nil,
      size: nil,
      description: nil,
      owners: [],
      icon: nil,
      created_at: nil,
      modified_at: nil,
      change_type: nil,
      lifecycle_state: :active,
      deleted_at: nil,
      attributes: permission_attributes(raw),
      raw: raw
    }
  end

  defp permission_attributes(raw) when is_map(raw) do
    %{
      "permission_id" => read_stringish(raw, ["id", :id, "permission_id", :permission_id]),
      "principal_type" => read_stringish(raw, ["type", :type]),
      "principal" => permission_principal(raw),
      "principal_key" =>
        read_stringish(raw, [
          "emailAddress",
          :emailAddress,
          "email_address",
          :email_address,
          "domain",
          :domain,
          "id",
          :id,
          "permission_id",
          :permission_id
        ]),
      "role" => read_stringish(raw, ["role", :role]),
      "access_rights" => permission_access_rights(raw),
      "inherited" => read_any(raw, ["inherited", :inherited, "inherited?", :inherited?]),
      "origin_resource_id" =>
        read_stringish(raw, [
          "permissionDetails.fileId",
          :permissionDetails_fileId,
          "origin_resource_id",
          :origin_resource_id
        ])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end

  defp map_embedded_permissions(raw) when is_map(raw) do
    case permission_entries(raw) do
      {entries, true} -> Enum.map(entries, &map_permission_record/1)
      {_entries, false} -> nil
    end
  end

  defp permission_entries(payload) do
    case read_any(payload, ["permissions", :permissions]) do
      entries when is_list(entries) ->
        {valid, invalid} = Enum.split_with(entries, &valid_permission_entry?/1)
        {valid, invalid == []}

      _ ->
        {[], false}
    end
  end

  defp valid_permission_entry?(entry) when is_map(entry) do
    id = read_stringish(entry, ["id", :id, "permission_id", :permission_id])
    is_binary(id) and id not in ["", "nil"] and String.trim(id) != ""
  end

  defp valid_permission_entry?(_entry), do: false

  defp permission_principal(raw) do
    channel = permission_principal_channel(raw)
    identifier = permission_principal_identifier(raw)

    if is_binary(channel) and is_binary(identifier) do
      %{"channel" => channel, "identifier" => identifier}
    end
  end

  defp permission_principal_channel(raw) do
    cond do
      read_stringish(raw, ["emailAddress", :emailAddress, "email_address", :email_address]) ->
        "email"

      read_stringish(raw, ["email", :email]) ->
        "email"

      true ->
        read_stringish(raw, ["channel", :channel, "principal_channel", :principal_channel])
    end
  end

  defp permission_principal_identifier(raw) do
    read_stringish(raw, [
      "emailAddress",
      :emailAddress,
      "email_address",
      :email_address,
      "email",
      :email,
      "channel_identifier",
      :channel_identifier,
      "principal_key",
      :principal_key
    ])
  end

  defp permission_access_rights(raw) do
    raw
    |> read_any(["access_rights", :access_rights])
    |> List.wrap()
    |> case do
      [] -> [read_stringish(raw, ["role", :role])]
      rights -> rights
    end
    |> Enum.flat_map(&canonical_access_rights/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp canonical_access_rights(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()

    cond do
      MapSet.member?(@provider_read_permissions, value) -> ["read"]
      MapSet.member?(@provider_edit_permissions, value) -> ["read", "edit", "move", "delete"]
      value in ["move", "delete"] -> [value]
      true -> []
    end
  end

  defp canonical_access_rights(_value), do: []

  defp maybe_embed_permissions_projection(params, %{provider: provider} = config)
       when is_map(params) and (is_binary(provider) or is_atom(provider)) do
    maybe_embed_permissions_projection(params, config, :list_items)
  end

  defp maybe_embed_permissions_projection(params, _), do: params

  defp maybe_embed_permissions_projection(params, %{provider: provider}, action_intent)
       when is_map(params) and (is_binary(provider) or is_atom(provider)) do
    if truthy?(Map.get(params, :include_permissions) || Map.get(params, "include_permissions")) do
      enrich_permissions_projection(provider, params, action_intent)
    else
      params
    end
  end

  defp enrich_permissions_projection(provider, params, action_intent) do
    provider = to_string(provider)

    with {:ok, action} <- resolve_action(provider, action_intent),
         true <- action_supports_input?(provider, action, :fields) do
      maybe_set_provider_permission_fields(provider, params, action_intent)
    else
      _ -> params
    end
  end

  defp action_supports_input?(provider, action, field) do
    module = catalog_module()

    provider_ref =
      map_get_atom(action, [:provider, "provider"]) ||
        Bridge.provider_to_bridge_key(to_string(provider))

    with true <- module_supports?(module, :describe_tool, 2),
         {:ok, descriptor} <- module.describe_tool({provider_ref, action.id}, []),
         true <- supports_input?(descriptor, field) do
      true
    else
      _ -> supports_input?(action, field)
    end
  end

  defp supports_input?(descriptor, field) do
    case read_any(descriptor, [:input, "input"]) do
      input when is_list(input) ->
        Enum.any?(input, fn entry ->
          is_map(entry) and read_any(entry, [:name, "name"]) in [field, Atom.to_string(field)]
        end)

      _ ->
        false
    end
  end

  defp maybe_set_provider_permission_fields("google_drive", params, :get_item_metadata) do
    permission_fields =
      "permissions(id,type,role,emailAddress,domain,displayName,allowFileDiscovery,deleted,expirationTime)"

    fields = Map.get(params, :fields) || Map.get(params, "fields")

    merged_fields =
      cond do
        is_binary(fields) and String.contains?(fields, "permissions(") ->
          fields

        is_binary(fields) ->
          fields <> ",#{permission_fields}"

        true ->
          default_google_drive_file_fields_with_permissions(permission_fields)
      end

    put_provider_param(params, :fields, merged_fields)
  end

  defp maybe_set_provider_permission_fields("google_drive", params, _action_intent) do
    permission_fields =
      "permissions(id,type,role,emailAddress,domain,displayName,allowFileDiscovery,deleted,expirationTime)"

    fields = Map.get(params, :fields) || Map.get(params, "fields")

    merged_fields =
      cond do
        is_binary(fields) and String.contains?(fields, "permissions(") ->
          fields

        is_binary(fields) and String.contains?(fields, "files(") ->
          Regex.replace(
            ~r/files\((.*?)\)/,
            fields,
            fn _all, inner ->
              "files(#{inner},#{permission_fields})"
            end,
            global: false
          )

        is_binary(fields) ->
          fields <> ",files(#{permission_fields})"

        true ->
          default_google_drive_list_fields_with_permissions(permission_fields)
      end

    put_provider_param(params, :fields, merged_fields)
  end

  defp maybe_set_provider_permission_fields(_provider, params, _action_intent), do: params

  defp default_google_drive_file_fields_with_permissions(permission_fields) do
    file_fields =
      "id,name,mimeType,description,webViewLink,webContentLink,iconLink,thumbnailLink,size,md5Checksum,createdTime,modifiedTime,parents,owners,shared,trashed,starred,driveId"

    "#{file_fields},#{permission_fields}"
  end

  defp default_google_drive_list_fields_with_permissions(permission_fields) do
    file_fields =
      "id,name,mimeType,description,webViewLink,webContentLink,iconLink,thumbnailLink,size,md5Checksum,createdTime,modifiedTime,parents,owners,shared,trashed,starred,driveId"

    "nextPageToken,files(#{file_fields},#{permission_fields})"
  end

  defp truthy?(value) when value in [true, "true", "1", 1], do: true
  defp truthy?(_), do: false

  defp fetch_required_string!(map, keys, kind_label) do
    case read_stringish(map, keys) do
      value when is_binary(value) and value != "" and value != "nil" -> value
      _ -> raise "missing required id while mapping #{kind_label} record"
    end
  end

  defp infer_item_kind(raw) do
    type = read_stringish(raw, ["type", :type])
    mime = read_stringish(raw, ["mimeType", :mimeType, "mime_type", :mime_type])

    if type in ["folder", "directory"] or mime == "application/vnd.google-apps.folder",
      do: :folder,
      else: :file
  end

  defp read_parent_ids(raw) do
    case read_any(raw, ["parents", :parents]) do
      list when is_list(list) ->
        Enum.filter(list, &is_binary/1)

      _ ->
        case read_stringish(raw, ["parent_id", :parent_id, "parent", :parent]) do
          nil -> []
          value -> [value]
        end
    end
  end

  defp read_owners(raw) do
    case read_any(raw, ["owners", :owners]) do
      list when is_list(list) ->
        list
        |> Enum.filter(&is_map/1)
        |> Enum.map(&normalize_owner/1)

      map when is_map(map) ->
        [normalize_owner(map)]

      _ ->
        []
    end
  end

  defp normalize_owner(owner) when is_map(owner) do
    %{
      display_name: read_stringish(owner, ["displayName", :displayName, "name", :name]),
      photo_url: read_stringish(owner, ["photoLink", :photoLink]),
      email: read_stringish(owner, ["emailAddress", :emailAddress, "email", :email]),
      id: read_stringish(owner, ["id", :id]),
      raw: owner
    }
  end

  defp read_datetime(raw, keys) do
    case read_stringish(raw, keys) do
      nil ->
        nil

      value ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _} -> dt
          _ -> nil
        end
    end
  end

  defp read_integer(raw, keys) do
    case read_any(raw, keys) do
      value when is_integer(value) ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {int, ""} -> int
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp build_provider_list_query(filters) when is_map(filters) do
    kind = map_get_string(filters, [:kind, "kind"])
    parent = map_get_string(filters, [:parent, "parent"])
    include_shared = normalized_boolean(filters, [:include_shared, "include_shared"], true)
    trashed = Map.get(filters, :trashed, Map.get(filters, "trashed", false))

    clauses =
      []
      |> maybe_add_clause(kind == "folder", "mimeType = 'application/vnd.google-apps.folder'")
      |> maybe_add_clause(
        true,
        parent_shared_clause(parent, include_shared)
      )
      |> maybe_add_clause(
        is_boolean(trashed),
        "trashed = #{if trashed, do: "true", else: "false"}"
      )

    Enum.join(clauses, " and ")
  end

  defp maybe_add_clause(clauses, true, clause) when is_binary(clause) and clause != "",
    do: [clause | clauses]

  defp maybe_add_clause(clauses, true, _clause), do: clauses

  defp maybe_add_clause(clauses, false, _clause), do: clauses

  defp parent_shared_clause(parent, include_shared) do
    parent_clause =
      if is_binary(parent) and String.trim(parent) != "",
        do: "'#{escape_query_value(parent)}' in parents",
        else: nil

    shared_clause = if include_shared, do: "sharedWithMe = true", else: nil

    case {parent_clause, shared_clause} do
      {nil, nil} -> nil
      {clause, nil} -> clause
      {nil, clause} -> clause
      {left, right} -> "(#{left} or #{right})"
    end
  end

  defp normalized_boolean(map, keys, default) when is_map(map) and is_list(keys) do
    map
    |> read_any(keys)
    |> to_boolean(default)
  end

  defp to_boolean(true, _default), do: true
  defp to_boolean(false, _default), do: false
  defp to_boolean("true", _default), do: true
  defp to_boolean("false", _default), do: false
  defp to_boolean("1", _default), do: true
  defp to_boolean("0", _default), do: false
  defp to_boolean(1, _default), do: true
  defp to_boolean(0, _default), do: false
  defp to_boolean(nil, default), do: default
  defp to_boolean(_value, default), do: default

  defp escape_query_value(value) when is_binary(value) do
    value |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")
  end

  defp sanitize_error(@drive_update, %ValidationError{reason: reason})
       when reason in [
              :cannot_move_into_self,
              :already_in_destination,
              :destination_ancestry_limit,
              :stale_destination,
              :invalid_move_record,
              :unsupported_move_changes
            ],
       do: reason

  defp sanitize_error(@drive_update, %ProviderError{reason: :move_not_confirmed}),
    do: :move_not_confirmed

  defp sanitize_error(@drive_update, %ProviderError{reason: :ancestry_lookup_failed} = error),
    do: sanitize_error(error)

  defp sanitize_error(@drive_update, %ProviderError{
         reason: :request_error,
         details: %{reason: %{reason: :timeout}}
       }),
       do: :update_outcome_uncertain

  defp sanitize_error(@drive_update, %ProviderError{status: status}) when status in [408, 504],
    do: :update_outcome_uncertain

  defp sanitize_error(_action_id, error), do: sanitize_error(error)

  defp sanitize_error(%{message: message} = reason) when is_binary(message) do
    provider = map_get_string(reason, [:provider, "provider"])
    status = map_get_integer(reason, [:status, "status"])

    details =
      reason
      |> Map.get(:details, %{})
      |> sanitize_map()

    display_message = Map.get(details, "message") || message

    code =
      cond do
        status == 403 ->
          :provider_forbidden

        status == 401 ->
          :provider_unauthorized

        status == 429 ->
          :provider_rate_limited

        status == 404 ->
          :provider_not_found

        map_get_atom(reason, [:reason, "reason"]) == :unsupported_auth_profile ->
          :unsupported_auth_profile

        true ->
          :provider_error
      end

    %{
      code: code,
      provider: provider,
      status: status,
      retryable: status in [408, 409, 425, 429, 500, 502, 503, 504],
      message: message,
      display_message: display_message,
      details: details
    }
  end

  defp sanitize_error(reason) when is_binary(reason),
    do: %{code: :provider_error, message: reason}

  defp sanitize_error(reason) do
    %{code: :provider_error, message: inspect(reason)}
  end

  defp sanitize_map(map) when is_map(map) do
    map
    |> maybe_from_struct()
    |> Enum.map(fn {k, v} -> {to_string(k), sanitize_value(v)} end)
    |> Map.new()
  end

  defp sanitize_map(_), do: %{}

  defp sanitize_value(value) when is_map(value), do: sanitize_map(value)
  defp sanitize_value(value) when is_list(value), do: Enum.map(value, &sanitize_value/1)
  defp sanitize_value(value) when is_binary(value), do: value
  defp sanitize_value(value) when is_number(value), do: value
  defp sanitize_value(value) when is_boolean(value), do: value
  defp sanitize_value(nil), do: nil
  defp sanitize_value(_), do: "[omitted]"

  defp maybe_from_struct(%_{} = struct), do: Map.from_struct(struct)
  defp maybe_from_struct(map), do: map

  defp map_get_string(map, keys) do
    case Enum.find_value(keys, &Map.get(map, &1)) do
      nil -> nil
      value when is_binary(value) -> value
      value when is_atom(value) -> Atom.to_string(value)
      other -> inspect(other)
    end
  end

  defp require_watch_address(params) when is_map(params) do
    require_stringish(params, [
      :address,
      "address",
      :webhook_url,
      "webhook_url",
      :callback_url,
      "callback_url"
    ])
  end

  defp watch_channel_id(params) when is_map(params) do
    case read_stringish(params, [:channel_id, "channel_id"]) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:ok, Ecto.UUID.generate()}
    end
  end

  defp normalize_watch_collection_result(payload, config, _params, channel_id, collection_id) do
    payload = payload_map(payload)
    channel = read_any(payload, [:channel, "channel"]) |> payload_map()

    resource_id =
      read_stringish(channel, [:resource_id, "resource_id", :resourceId, "resourceId"])

    expiration = read_stringish(channel, [:expiration, "expiration"])
    resolved_channel_id = read_stringish(channel, [:id, "id"]) || channel_id
    checkpoint = read_stringish(payload, [:checkpoint, "checkpoint", :cursor, "cursor"])

    result_collection_id =
      read_stringish(payload, [:collection_id, "collection_id"]) || collection_id

    %{
      status: "watched",
      provider: to_string(config.provider),
      channel_id: resolved_channel_id,
      resource_id: resource_id,
      file_id: result_collection_id,
      collection_id: result_collection_id,
      checkpoint: checkpoint,
      expiration: expiration,
      raw: payload,
      metadata: %{
        "watch" => %{
          "provider" => to_string(config.provider),
          "channel_id" => resolved_channel_id,
          "resource_id" => resource_id,
          "file_id" => result_collection_id,
          "collection_id" => result_collection_id,
          "kind" => "collection",
          "checkpoint" => checkpoint,
          "expiration" => expiration
        }
      }
    }
  end

  defp require_stringish(map, keys) when is_map(map) do
    case read_stringish(map, keys) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_param, hd(keys)}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_param, hd(keys)}}
    end
  end

  defp payload_map(value) when is_map(value), do: value
  defp payload_map(_value), do: %{}

  defp map_get_integer(map, keys) do
    case Enum.find_value(keys, &Map.get(map, &1)) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  defp map_get_map(map, keys) do
    case Enum.find_value(keys, &Map.get(map, &1)) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp map_get_atom(map, keys) do
    case Enum.find_value(keys, &Map.get(map, &1)) do
      value when is_atom(value) -> value
      _ -> nil
    end
  end

  defp ensure_supported_watch_mechanism("webhook"), do: :ok
  defp ensure_supported_watch_mechanism(_), do: {:error, :unsupported}

  defp resolve_watch_trigger(provider, "webhook") do
    resolve_webhook_trigger(provider)
  end

  defp resolve_watch_trigger(_provider, _mechanism), do: {:error, :unsupported}

  defp resolve_webhook_trigger(provider) do
    with {:ok, tools} <- provider_tools(provider, :watch_changes_webhook),
         trigger when not is_nil(trigger) <- find_webhook_watch_trigger(tools) do
      {:ok, trigger}
    else
      nil -> {:error, :unsupported}
      _ -> {:error, :unsupported}
    end
  end

  defp normalize_webhook_delivery(trigger, payload) do
    with {:ok, handler} <- webhook_trigger_handler(trigger),
         {:ok, delivery} <- normalize_webhook_delivery_with_handler(handler, payload),
         {:ok, delivery_map} <- delivery_to_map(delivery) do
      if sync_webhook_delivery?(delivery_map) do
        {:ignore, :sync_notification}
      else
        {:ok, delivery}
      end
    end
  end

  defp webhook_trigger_handler(%ToolEntry{
         integration_module: integration,
         id: id,
         module: module
       })
       when is_atom(integration) and is_binary(id) do
    with true <- module_supports?(Jido.Connect, :trigger, 2) || {:error, :unsupported},
         {:ok, trigger} <- Jido.Connect.trigger(integration, id),
         handler when is_atom(handler) and not is_nil(handler) <- Map.get(trigger, :handler) do
      {:ok, handler}
    else
      _ -> webhook_trigger_module(module)
    end
  end

  defp webhook_trigger_handler(trigger) when is_map(trigger) do
    handler = map_get_atom(trigger, [:handler, "handler"])

    cond do
      not is_nil(handler) ->
        {:ok, handler}

      integration = map_get_atom(trigger, [:integration_module, "integration_module"]) ->
        trigger_id = Map.get(trigger, :id) || Map.get(trigger, "id")

        with true <- is_binary(trigger_id) || {:error, :unsupported},
             true <- module_supports?(Jido.Connect, :trigger, 2) || {:error, :unsupported},
             {:ok, spec} <- Jido.Connect.trigger(integration, trigger_id),
             spec_handler when is_atom(spec_handler) and not is_nil(spec_handler) <-
               Map.get(spec, :handler) do
          {:ok, spec_handler}
        else
          _ -> webhook_trigger_module(map_get_atom(trigger, [:module, "module"]))
        end

      true ->
        webhook_trigger_module(map_get_atom(trigger, [:module, "module"]))
    end
  end

  defp webhook_trigger_handler(_), do: {:error, :unsupported}

  defp webhook_trigger_module(module) when is_atom(module) and not is_nil(module),
    do: {:ok, module}

  defp webhook_trigger_module(_), do: {:error, :unsupported}

  defp normalize_webhook_delivery_with_handler(handler, payload) do
    case webhook_handler_callback(handler) do
      :channel_notification ->
        payload
        |> then(&handler.normalize_channel_notification(webhook_headers(&1), webhook_body(&1)))
        |> wrap_normalized_signal()

      :signal ->
        payload
        |> handler.normalize_signal()
        |> wrap_normalized_signal()

      :unsupported ->
        {:error, :unsupported}
    end
  end

  defp webhook_handler_callback(handler) do
    cond do
      module_supports?(handler, :normalize_channel_notification, 2) -> :channel_notification
      module_supports?(handler, :normalize_signal, 1) -> :signal
      true -> :unsupported
    end
  end

  defp webhook_headers(payload),
    do: Map.get(payload, "headers") || Map.get(payload, :headers) || %{}

  defp webhook_body(payload) do
    Map.get(payload, "payload") || Map.get(payload, :payload) || Map.get(payload, "raw") ||
      Map.get(payload, :raw) || Map.get(payload, "raw_body") || Map.get(payload, :raw_body)
  end

  defp wrap_normalized_signal({:ok, %{normalized_signal: _} = delivery}), do: {:ok, delivery}
  defp wrap_normalized_signal({:ok, %{"normalized_signal" => _} = delivery}), do: {:ok, delivery}

  defp wrap_normalized_signal({:ok, signal}) when is_map(signal),
    do: {:ok, %{normalized_signal: signal}}

  defp wrap_normalized_signal({:ok, _signal}), do: {:error, :invalid_delivery}
  defp wrap_normalized_signal({:error, reason}), do: {:error, reason}
  defp wrap_normalized_signal(other), do: other

  defp sync_webhook_delivery?(delivery_map) when is_map(delivery_map) do
    signal =
      Map.get(delivery_map, :normalized_signal) || Map.get(delivery_map, "normalized_signal") ||
        %{}

    signal_state =
      if is_map(signal), do: Map.get(signal, :resource_state) || Map.get(signal, "resource_state")

    delivery_event = Map.get(delivery_map, :event) || Map.get(delivery_map, "event")

    signal_state == "sync" or delivery_event == "sync"
  end

  defp enqueue_webhook_job(config, payload, trigger, delivery_map) do
    args = %{
      "config_id" => Map.get(config, :id),
      "provider" => to_string(config.provider),
      "trigger_id" => trigger.id,
      "payload" => payload,
      "delivery" => delivery_map
    }

    args
    |> webhook_worker_module().new()
    |> oban_module().insert()
    |> case do
      {:ok, job} -> {:ok, job}
      {:error, reason} -> {:error, {:webhook_enqueue_failed, reason}}
    end
  end

  defp fetch_webhook_config(%{"config_id" => id, "provider" => provider}) do
    case Repo.get(ChannelConfig, id) do
      %ChannelConfig{archived_at: %DateTime{}} ->
        {:cancel, :connector_archived}

      %ChannelConfig{enabled: false} ->
        {:cancel, :connector_disabled}

      %ChannelConfig{kind: "data_source", provider: config_provider} = config ->
        if to_string(config_provider) == to_string(provider) do
          {:ok, config}
        else
          {:cancel, :provider_mismatch}
        end

      _ ->
        {:cancel, :config_not_found}
    end
  end

  defp fetch_webhook_config(_), do: {:cancel, :missing_config}

  defp fetch_webhook_trigger(%{"trigger_id" => trigger_id}) when is_binary(trigger_id),
    do: {:ok, %{id: trigger_id}}

  defp fetch_webhook_trigger(_), do: {:cancel, :missing_trigger_id}

  defp fetch_webhook_payload(%{"payload" => payload}) when is_map(payload), do: {:ok, payload}
  defp fetch_webhook_payload(_), do: {:cancel, :missing_payload}

  defp fetch_webhook_delivery(%{"delivery" => delivery}) when is_map(delivery),
    do: {:ok, delivery}

  defp fetch_webhook_delivery(_), do: {:cancel, :missing_delivery}

  defp process_webhook_delivery(config, payload, trigger, delivery_map) do
    with {:ok, watch_channel} <- resolve_watch_channel(config, delivery_map) do
      case watch_channel_kind(watch_channel) do
        "collection" ->
          process_collection_webhook_delivery(
            config,
            payload,
            trigger,
            delivery_map,
            watch_channel
          )

        "folder" ->
          process_collection_webhook_delivery(
            config,
            payload,
            trigger,
            delivery_map,
            watch_channel
          )

        _ ->
          process_file_webhook_delivery(config, payload, trigger, delivery_map, watch_channel)
      end
    end
  end

  defp process_file_webhook_delivery(config, payload, trigger, delivery_map, watch_channel) do
    with {:ok, record} <- load_changed_record(config, delivery_map) do
      dispatch_watch_changes_to_engine(config, payload, trigger, delivery_map, watch_channel, %{
        records: [record]
      })
    end
  end

  defp process_collection_webhook_delivery(config, payload, trigger, delivery_map, watch_channel) do
    with {:ok, changes} <- list_collection_changes(config, watch_channel),
         {:ok, signals} <- normalize_watch_signals(config, changes) do
      dispatch_watch_changes_to_engine(config, payload, trigger, delivery_map, watch_channel, %{
        signals: signals,
        checkpoint: watch_channel_checkpoint(watch_channel),
        next_checkpoint: read_stringish(changes, [:checkpoint, "checkpoint", :cursor, "cursor"])
      })
    end
  end

  defp normalize_watch_signals(config, changes) do
    signals =
      changes
      |> read_any([:signals, "signals"])
      |> List.wrap()
      |> Enum.map(fn signal ->
        record = read_any(signal, [:record, "record"])

        if is_map(record) and not deleted_signal?(signal) do
          record = normalize_changed_record(config, record, signal)

          signal |> Map.delete("record") |> Map.put(:record, record)
        else
          signal
        end
      end)

    DataSourceBridge.seal_response({:ok, signals}, config)
  end

  defp resolve_watch_channel(config, delivery_map) do
    signal = normalized_delivery_signal(delivery_map)

    request = %{
      provider: to_string(config.provider),
      config_id: Map.get(config, :id),
      channel_id: read_stringish(signal, [:channel_id, "channel_id"]),
      resource_id: read_stringish(signal, [:resource_id, "resource_id"]),
      delivery: delivery_map
    }

    event = Event.new(request, :engine, opts: [action: :resolve_data_source_watch_channel])

    case node_router_module().dispatch(event).response do
      {:ok, watch_channel} -> {:ok, watch_channel}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  defp list_collection_changes(config, watch_channel) do
    params =
      %{
        checkpoint: watch_channel_checkpoint(watch_channel),
        collection_id: watch_channel_collection_id(watch_channel)
      }
      |> compact_nil_values()

    invoke_intent(config, :list_collection_changes, params)
  end

  defp compact_nil_values(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp watch_channel_collection_id(watch_channel) do
    case watch_channel_target_provider_id(watch_channel) do
      "changes" -> nil
      other -> other
    end
  end

  defp dispatch_watch_changes_to_engine(
         config,
         payload,
         trigger,
         delivery_map,
         watch_channel,
         attrs
       ) do
    attrs =
      Map.update(
        attrs,
        :records,
        [],
        &Enum.map(&1, fn record -> put_external_record_attrs(config, record) end)
      )

    request =
      attrs
      |> Map.put(:watch_channel_id, Map.fetch!(watch_channel, :id))
      |> Map.put(:provider, to_string(config.provider))
      |> Map.put(:config_id, Map.get(config, :id))
      |> Map.put(:target_kind, watch_channel_kind(watch_channel))
      |> Map.put(:target_provider_id, watch_channel_target_provider_id(watch_channel))
      |> Map.put(:target_source, Map.get(watch_channel, :target_source))
      |> Map.put(:delivery, delivery_map)
      |> Map.put(:payload, payload)
      |> Map.put(:trigger_id, trigger.id)
      |> Map.put(:params, %{
        mode: :async,
        provider: config.provider,
        config_id: Map.get(config, :id),
        trigger_id: trigger.id,
        delivery: delivery_map,
        payload: payload
      })

    # Async dispatch acknowledges NodeRouter handoff only; webhook processing must not wait for ingestion completion.
    event =
      Event.new(request, :engine,
        type: :async,
        opts: [action: :process_data_source_watch_changes]
      )

    case node_router_module().dispatch(event).response do
      {:error, reason} -> {:error, reason}
      _ -> :ok
    end
  end

  defp watch_channel_kind(watch_channel),
    do: read_stringish(watch_channel, [:target_kind, "target_kind"]) || "file"

  defp watch_channel_checkpoint(watch_channel),
    do: read_stringish(watch_channel, [:checkpoint, "checkpoint"])

  defp watch_channel_target_provider_id(watch_channel),
    do: read_stringish(watch_channel, [:target_provider_id, "target_provider_id"])

  defp put_external_record_attrs(config, %Record{} = record) do
    attrs =
      (record.attributes || %{})
      |> Map.put_new("provider", to_string(config.provider))
      |> Map.put_new("config_id", to_string(Map.get(config, :id)))
      |> Map.put_new("provider_record_id", record.id)

    %{record | attributes: attrs}
  end

  defp put_external_record_attrs(_config, record), do: record

  defp normalized_delivery_signal(delivery_map) when is_map(delivery_map) do
    Map.get(delivery_map, :normalized_signal) || Map.get(delivery_map, "normalized_signal") || %{}
  end

  defp normalized_delivery_signal(_delivery_map), do: %{}

  defp delivery_to_map(delivery) when is_struct(delivery) do
    {:ok, Map.from_struct(delivery)}
  rescue
    _ -> {:error, :invalid_delivery}
  end

  defp delivery_to_map(delivery) when is_map(delivery), do: {:ok, delivery}

  defp load_changed_record(config, delivery_map) do
    signal =
      Map.get(delivery_map, :normalized_signal) || Map.get(delivery_map, "normalized_signal") ||
        %{}

    file_id =
      read_stringish(signal, [:file_id, "file_id", :id, "id"]) ||
        read_stringish(signal, [:resource_id, "resource_id"])

    if is_nil(file_id) do
      {:error, :missing_record_id}
    else
      if deleted_signal?(signal),
        do: {:ok, tombstone_record(file_id, signal)},
        else: fetch_or_build_record(config, file_id, signal)
    end
  end

  defp fetch_or_build_record(config, file_id, signal) do
    case invoke_intent(config, :get_item_metadata, %{file_id: file_id}) do
      {:ok, payload} ->
        raw = read_any(payload, [:file, "file"]) || payload

        record = normalize_changed_record(config, raw, signal)

        DataSourceBridge.seal_response({:ok, record}, config)

      _ ->
        {:ok,
         %Record{id: file_id, kind: :file, raw: %{}, attributes: %{}}
         |> apply_signal_change(signal)}
    end
  end

  defp normalize_changed_record(config, raw, signal) do
    raw
    |> map_file_record()
    |> apply_signal_change(signal)
    |> then(&put_external_record_attrs(config, &1))
  end

  defp deleted_signal?(signal) when is_map(signal) do
    Map.get(signal, :removed?) == true or
      Map.get(signal, "removed?") == true or
      Map.get(signal, :removed) == true or
      Map.get(signal, "removed") == true or
      Map.get(signal, :deleted) == true or
      Map.get(signal, "deleted") == true or
      Map.get(signal, :change_type) in ["deleted", :deleted] or
      Map.get(signal, "change_type") in ["deleted", :deleted]
  end

  defp deleted_signal?(_), do: false

  defp tombstone_record(file_id, signal) do
    %Record{id: file_id, kind: :file, raw: %{}, attributes: %{}}
    |> apply_signal_change(signal)
  end

  defp apply_signal_change(%Record{} = record, signal) when is_map(signal) do
    change_type = signal_change_type(signal)
    lifecycle_state = lifecycle_state_for_change(change_type)
    deleted_at = signal_deleted_at(signal)

    %{record | change_type: change_type, lifecycle_state: lifecycle_state, deleted_at: deleted_at}
  end

  defp apply_signal_change(%Record{} = record, _), do: record

  defp signal_change_type(signal) when is_map(signal) do
    case Map.get(signal, :change_type) || Map.get(signal, "change_type") do
      value when value in ["created", :created] -> :created
      value when value in ["deleted", :deleted] -> :deleted
      value when value in ["permission_changed", :permission_changed] -> :permission_changed
      value when value in ["permissions_changed", :permissions_changed] -> :permissions_changed
      _ -> if(deleted_signal?(signal), do: :deleted, else: :updated)
    end
  end

  defp lifecycle_state_for_change(:deleted), do: :deleted
  defp lifecycle_state_for_change(_), do: :active

  defp signal_deleted_at(signal) when is_map(signal) do
    case Map.get(signal, :time) || Map.get(signal, "time") do
      value when is_binary(value) -> parse_iso_datetime(value)
      _ -> nil
    end
  end

  defp parse_iso_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp resolve_action(provider, capability) do
    with {:ok, tools} <- provider_tools(provider, capability) do
      resolve_action_spec(tools, capability, provider)
    end
  end

  defp resolve_action_spec(_tools, capability, _provider)
       when capability in [:watch_changes_webhook, :receive_change_webhook],
       do: {:error, :unsupported}

  defp resolve_action_spec(tools, :list_items, provider),
    do: resolve_action_by_candidates(tools, provider, :list_items)

  defp resolve_action_spec(tools, :count_items, provider),
    do: resolve_action_by_candidates(tools, provider, :list_items)

  defp resolve_action_spec(tools, :list_principals, provider),
    do: resolve_action_by_candidates(tools, provider, :list_principals)

  defp resolve_action_spec(tools, :count_principals, provider),
    do: resolve_action_by_candidates(tools, provider, :list_principals)

  defp resolve_action_spec(tools, :get_item_metadata, provider),
    do: resolve_action_by_candidates(tools, provider, :get_item_metadata)

  defp resolve_action_spec(tools, :list_item_versions, provider),
    do: resolve_action_by_candidates(tools, provider, :list_item_versions)

  defp resolve_action_spec(tools, :download_items, provider),
    do: resolve_action_by_candidates(tools, provider, :download_items)

  defp resolve_action_spec(tools, :get_export_options, provider),
    do: resolve_action_by_candidates(tools, provider, :get_export_options)

  defp resolve_action_spec(tools, :watch_item, provider),
    do: resolve_action_by_candidates(tools, provider, :watch_item)

  defp resolve_action_spec(tools, :watch_collection, provider),
    do: resolve_action_by_candidates(tools, provider, :watch_collection)

  defp resolve_action_spec(tools, :list_collection_changes, provider),
    do: resolve_action_by_candidates(tools, provider, :list_collection_changes)

  defp resolve_action_spec(tools, :unwatch_item, provider),
    do: resolve_action_by_candidates(tools, provider, :unwatch_item)

  defp resolve_action_spec(tools, :create_item, provider),
    do: resolve_create_item_contract(tools, provider)

  defp resolve_action_spec(tools, :update_item, provider),
    do: resolve_action_by_candidates(tools, provider, :update_item)

  defp resolve_action_spec(tools, :delete_item, provider),
    do: resolve_action_by_candidates(tools, provider, :delete_item)

  defp resolve_action_spec(tools, :search_items, provider),
    do: resolve_action_by_candidates(tools, provider, :search_items)

  defp resolve_action_spec(tools, :sheet_inspect, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_inspect)

  defp resolve_action_spec(tools, :sheet_get, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_get)

  defp resolve_action_spec(tools, :sheet_create, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_create)

  defp resolve_action_spec(tools, :sheet_add_tab, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_add_tab)

  defp resolve_action_spec(tools, :sheet_update_values, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_update_values)

  defp resolve_action_spec(tools, :sheet_append_values, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_append_values)

  defp resolve_action_spec(tools, :sheet_clear_values, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_clear_values)

  defp resolve_action_spec(tools, :sheet_delete_tab, provider),
    do: resolve_action_by_candidates(tools, provider, :sheet_delete_tab)

  defp resolve_action_spec(_tools, _capability, _provider), do: {:error, :unsupported}

  defp resolve_action_spec(tools, :download_items, provider, params)
       when is_list(tools) and is_map(params) do
    if export_requested?(params) do
      resolve_action_by_candidates(tools, provider, :export_items)
      |> case do
        {:ok, _} = ok -> ok
        _ -> resolve_action_by_candidates(tools, provider, :download_items)
      end
    else
      resolve_action_by_candidates(tools, provider, :download_items)
    end
  end

  defp resolve_action_spec(tools, :create_item, provider, params)
       when is_list(tools) and is_map(params) do
    cond do
      folder_create_requested?(params) ->
        resolve_create_action(tools, provider, :folder, :create, ["folder.create"])
        |> case do
          {:ok, _} = ok -> ok
          _ -> maybe_resolve_explicit_mime_file_create(tools, provider, params)
        end

      content_file_create_requested?(params) ->
        resolve_create_action(tools, provider, :file, :upload, ["file.upload"])

      true ->
        resolve_create_action(tools, provider, :file, :create, ["file.create"])
    end
  end

  defp resolve_action_by_candidates(tools, provider, capability)
       when is_list(tools) and not is_nil(provider) do
    resolve_action_by_suffixes(
      tools,
      provider,
      capability_tool_candidates(capability),
      capability
    )
  end

  defp resolve_action_by_candidates(_tools, _provider, _capability), do: {:error, :unsupported}

  defp resolve_action_by_suffixes(tools, provider, suffixes, capability)

  defp resolve_action_by_suffixes(tools, provider, suffixes, capability)
       when is_list(tools) and not is_nil(provider) and is_list(suffixes) do
    Enum.reduce_while(suffixes, {:error, :unsupported}, fn suffix, _acc ->
      matches = find_actions_by_suffix(tools, suffix)

      case matches do
        [action] ->
          {:halt, {:ok, action}}

        [] ->
          {:cont, {:error, :unsupported}}

        many ->
          {:halt,
           {:error,
            {:ambiguous_action_resolution,
             %{
               provider: provider,
               capability: capability,
               suffix: suffix,
               action_ids: Enum.map(many, & &1.id)
             }}}}
      end
    end)
  end

  defp resolve_action_by_suffixes(_tools, _provider, _suffixes, _capability),
    do: {:error, :unsupported}

  defp capability_tool_candidates(capability),
    do: ProviderCatalog.capability_action_suffixes(capability)

  defp resolve_create_item_contract(tools, provider) when is_list(tools) do
    with {:ok, _actions} <- resolve_create_item_actions(tools, provider) do
      {:ok, true}
    end
  end

  defp resolve_create_item_actions(tools, provider) do
    with {:ok, file_create} <-
           resolve_create_action(tools, provider, :file, :create, ["file.create"]),
         {:ok, file_upload} <-
           resolve_create_action(tools, provider, :file, :upload, ["file.upload"]),
         {:ok, folder_create} <-
           resolve_create_action(tools, provider, :folder, :create, ["folder.create"]) do
      {:ok, [file_create, file_upload, folder_create]}
    end
  end

  defp resolve_create_action(tools, provider, resource, verb, legacy_suffixes) do
    resolve_action_by_resource_verb(tools, resource, verb)
    |> case do
      {:ok, _} = ok -> ok
      _ -> resolve_action_by_suffixes(tools, provider, legacy_suffixes, :create_item)
    end
  end

  defp maybe_resolve_explicit_mime_file_create(tools, provider, params) do
    case read_any(params, [:mime_type, "mime_type", :mimeType, "mimeType"]) do
      value when is_binary(value) and value != "" ->
        resolve_create_action(tools, provider, :file, :create, ["file.create"])

      _ ->
        {:error, :unsupported}
    end
  end

  defp resolve_action_by_resource_verb(tools, resource, verb) do
    tools
    |> Enum.filter(fn tool ->
      map_get_atom(tool, [:resource, "resource"]) == resource and
        map_get_atom(tool, [:verb, "verb"]) == verb and
        map_get_atom(tool, [:type, "type"]) == :action
    end)
    |> case do
      [action] ->
        {:ok, action}

      [] ->
        {:error, :unsupported}

      many ->
        {:error,
         {:ambiguous_action_resolution,
          %{resource: resource, verb: verb, action_ids: Enum.map(many, & &1.id)}}}
    end
  end

  defp content_file_create_requested?(params) when is_map(params) do
    content_present?(read_any(params, [:content, "content"])) and
      not folder_create_requested?(params)
  end

  defp content_present?(value) when is_binary(value), do: String.trim(value) != ""
  defp content_present?(nil), do: false
  defp content_present?(_value), do: true

  defp folder_create_requested?(params) do
    read_any(params, [:kind, "kind", :type, "type"]) in [:folder, "folder"] or
      read_any(params, [:mime_type, "mime_type", :mimeType, "mimeType"]) ==
        "application/vnd.google-apps.folder"
  end

  defp find_actions_by_suffix(tools, suffix) when is_binary(suffix) do
    Enum.filter(tools, fn
      %ToolEntry{id: tool_id, type: :action} ->
        String.ends_with?(tool_id, suffix)

      %{id: tool_id} = tool ->
        is_binary(tool_id) and String.ends_with?(tool_id, suffix) and
          map_get_atom(tool, [:type, "type"]) == :action

      _ ->
        false
    end)
  end

  defp find_actions_by_suffix(_tools, _suffix), do: []

  defp export_requested?(params) when is_map(params) do
    case read_stringish(params, [:export_mime_type, "export_mime_type"]) do
      value when is_binary(value) -> String.trim(value) != ""
      _ -> false
    end
  end

  defp maybe_apply_default_export_mime_type(config, params)
       when is_map(config) and is_map(params) do
    if export_requested?(params), do: params, else: put_default_export_mime_type(config, params)
  end

  defp put_default_export_mime_type(config, params) do
    document_mime_type = read_stringish(params, [:document_mime_type, "document_mime_type"])

    export_mime_type =
      config
      |> Map.get(:settings, %{})
      |> Map.get("connect", %{})
      |> Map.get("export_defaults_by_native_mime", %{})
      |> Map.get(document_mime_type)

    with value when is_binary(value) <- export_mime_type,
         trimmed when trimmed != "" <- String.trim(value) do
      put_provider_param(params, :export_mime_type, trimmed)
    else
      _ -> params
    end
  end

  defp find_webhook_watch_trigger(tools) do
    Enum.find(tools, &match_webhook_watch_trigger?/1)
  end

  defp match_webhook_watch_trigger?(%ToolEntry{} = tool),
    do: tool.type == :trigger and tool.trigger_kind == :webhook and tool.verb == :watch

  defp match_webhook_watch_trigger?(tool) when is_map(tool),
    do:
      map_get_atom(tool, [:type, "type"]) == :trigger and
        map_get_atom(tool, [:trigger_kind, "trigger_kind", :kind, "kind"]) == :webhook and
        map_get_atom(tool, [:verb, "verb"]) == :watch

  defp match_webhook_watch_trigger?(_), do: false

  defp normalize_runtime_profile(runtime, action) when is_map(runtime) do
    allowed_profiles = normalize_allowed_profiles(Authorization.operation_auth_profiles(action))
    owner_type = runtime.grant.owner_type |> to_string()
    current_profile = map_get_atom(runtime.connection, [:profile, "profile"])

    profile =
      choose_runtime_profile(
        current_profile,
        owner_type_profile_candidates(owner_type),
        allowed_profiles
      )

    %{
      runtime
      | connection: Map.put(runtime.connection, :profile, profile),
        lease: Map.put(runtime.lease, :profile, profile)
    }
  end

  defp choose_runtime_profile(current_profile, _preferred_profiles, []), do: current_profile

  defp choose_runtime_profile(current_profile, preferred_profiles, allowed_profiles) do
    if not is_nil(current_profile) and current_profile in allowed_profiles do
      current_profile
    else
      Enum.find(preferred_profiles, &(&1 in allowed_profiles)) ||
        List.first(allowed_profiles) ||
        current_profile
    end
  end

  defp normalize_allowed_profiles(profiles) when is_list(profiles) do
    profiles
    |> Enum.map(&normalize_allowed_profile/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_allowed_profiles(_), do: []

  defp normalize_allowed_profile(profile) when is_atom(profile), do: profile

  defp normalize_allowed_profile(profile) when is_binary(profile) do
    if profile == "" do
      nil
    else
      String.to_existing_atom(profile)
    end
  rescue
    _ -> nil
  end

  defp normalize_allowed_profile(_), do: nil

  defp owner_type_profile_candidates("org"), do: [:org, :user]
  defp owner_type_profile_candidates("app_user"), do: [:app_user, :user]
  defp owner_type_profile_candidates("user"), do: [:user]
  defp owner_type_profile_candidates(_), do: [:user]

  defp provider_required_scopes(provider) do
    {:ok, snapshot} = capability_snapshot(%{provider: provider})
    collect_required_scopes(snapshot, provider)
  end

  defp collect_required_scopes(%{resolved: resolved}, provider) when is_map(resolved) do
    {scopes, _cache} =
      resolved
      |> Map.keys()
      |> Enum.reduce({[], %{}}, fn capability, {acc_scopes, cache} ->
        {capability_scopes, cache} = collect_capability_scopes(provider, capability, cache)
        {acc_scopes ++ capability_scopes, cache}
      end)

    scopes
    |> Enum.map(fn
      scope when is_binary(scope) -> String.trim(scope)
      scope when is_atom(scope) -> scope |> to_string() |> String.trim()
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp collect_capability_scopes(_provider, capability, cache)
       when capability in [:watch_changes_webhook, :receive_change_webhook],
       do: {[], cache}

  defp collect_capability_scopes(provider, :create_item, cache) do
    {tools, cache} = tools_for_capability(provider, :create_item, cache)

    scopes =
      case resolve_create_item_actions(tools, provider) do
        {:ok, actions} ->
          Enum.flat_map(actions, fn action -> List.wrap(Map.get(action, :scopes, [])) end)

        _ ->
          []
      end

    {scopes, cache}
  end

  defp collect_capability_scopes(provider, capability, cache) do
    if ProviderCatalog.capability_action_suffixes(capability) == [] do
      {[], cache}
    else
      {tools, cache} = tools_for_capability(provider, capability, cache)

      scopes =
        case resolve_action_spec(tools, capability, provider) do
          {:ok, action} when is_map(action) -> List.wrap(Map.get(action, :scopes, []))
          _ -> []
        end

      {scopes, cache}
    end
  end

  defp tools_for_capability(provider, capability, cache) when is_map(cache) do
    connector_provider =
      ProviderCatalog.connector_provider_for_capability(to_string(provider), capability)

    case Map.fetch(cache, connector_provider) do
      {:ok, tools} ->
        {tools, cache}

      :error ->
        tools =
          case provider_tools(provider, capability) do
            {:ok, list} when is_list(list) -> list
            _ -> []
          end

        {tools, Map.put(cache, connector_provider, tools)}
    end
  end

  defp build_stats_from_resources(resources) when is_list(resources) do
    entries = Enum.filter(resources, &is_map/1)

    folders = Enum.filter(entries, &folder_resource?/1)
    files = Enum.reject(entries, &folder_resource?/1)

    principals =
      entries
      |> Enum.flat_map(&resource_principals/1)
      |> MapSet.new()

    %{
      files_count: length(files),
      folders_count: length(folders),
      principals_count: MapSet.size(principals),
      root_folders:
        folders
        |> Enum.filter(&root_folder?/1)
        |> Enum.map(&folder_label/1)
        |> Enum.uniq()
        |> Enum.sort()
    }
  end

  defp build_stats_from_resources(_),
    do: %{files_count: nil, folders_count: nil, principals_count: nil, root_folders: nil}

  defp folder_resource?(resource) when is_map(resource) do
    type = read_stringish(resource, ["type", :type])
    mime = read_stringish(resource, ["mimeType", :mimeType, "mime_type", :mime_type])

    type in ["folder", "directory"] or mime == "application/vnd.google-apps.folder"
  end

  defp root_folder?(resource) when is_map(resource) do
    case read_any(resource, ["parents", :parents, "parent_id", :parent_id, "parent", :parent]) do
      nil -> true
      [] -> true
      "" -> true
      _ -> false
    end
  end

  defp folder_label(resource) do
    read_stringish(resource, ["name", :name, "title", :title, "id", :id]) || "Unnamed"
  end

  defp resource_principals(resource) when is_map(resource) do
    permission_sets =
      [read_any(resource, ["permissions", :permissions]), read_any(resource, ["owners", :owners])]
      |> Enum.flat_map(fn
        nil -> []
        list when is_list(list) -> list
        map when is_map(map) -> [map]
        _ -> []
      end)

    Enum.flat_map(permission_sets, &principal_keys/1)
  end

  defp principal_keys(permission) when is_map(permission) do
    fields = [
      read_stringish(permission, ["id", :id]),
      read_stringish(permission, ["emailAddress", :emailAddress, "email", :email]),
      read_stringish(permission, ["domain", :domain]),
      read_stringish(permission, ["type", :type])
    ]

    case Enum.find(fields, &(is_binary(&1) and String.trim(&1) != "")) do
      nil -> []
      _ -> [Enum.map_join(fields, "|", &(&1 || ""))]
    end
  end

  defp principal_keys(_), do: []

  defp read_any(map, keys), do: MapUtils.read_any(map, keys)

  defp read_list(map, keys, default) when is_map(map) do
    case read_any(map, keys) do
      list when is_list(list) -> list
      _ -> default
    end
  end

  defp read_stringish(map, keys) do
    MapUtils.read_stringish(map, keys)
  end

  defp engine_get_active_grant(params) when is_map(params) do
    event = Event.new(params, :engine, opts: [action: :connect_get_active_grant])
    node_router_module().dispatch(event).response
  end

  defp engine_fetch_credential(credential_id) do
    event =
      Event.new(%{credential_id: credential_id}, :engine,
        opts: [action: :connect_fetch_credential]
      )

    node_router_module().dispatch(event).response
  end

  defp maybe_refresh_grant_access_token(%{auth_kind: "jwt_bearer"} = grant, credential) do
    # Intentionally synchronous: runtime execution needs a fresh token now.
    # Failures are treated as non-fatal and fall back to the existing grant.
    if grant_access_token_stale?(grant) do
      with {:ok, token_payload} <- mint_grant_access_token(grant, credential),
           {:ok, refreshed} <- engine_update_grant_token_cache(grant, token_payload) do
        {:ok, refreshed}
      else
        {:error, _} -> {:ok, grant}
      end
    else
      {:ok, grant}
    end
  end

  defp maybe_refresh_grant_access_token(grant, _credential), do: {:ok, grant}

  defp grant_access_token_stale?(%Connect.Grant{} = grant) do
    now = DateTime.utc_now()
    threshold = DateTime.add(now, 120, :second)

    token_missing? = not (is_binary(grant.access_token) and grant.access_token != "")
    expires_at = grant.expires_at
    expires_soon? = is_nil(expires_at) or DateTime.compare(expires_at, threshold) != :gt

    token_missing? or expires_soon?
  end

  defp grant_access_token_stale?(grant) when is_map(grant) do
    now = DateTime.utc_now()
    threshold = DateTime.add(now, 120, :second)

    access_token = Map.get(grant, :access_token)
    expires_at = Map.get(grant, :expires_at)

    token_missing? = not (is_binary(access_token) and access_token != "")
    expires_soon? = is_nil(expires_at) or DateTime.compare(expires_at, threshold) != :gt

    token_missing? or expires_soon?
  end

  defp mint_grant_access_token(
         %Connect.Grant{provider: "google_drive", auth_kind: "jwt_bearer"} = grant,
         %Connect.Credential{} = credential
       ) do
    scopes = Scopes.normalize(grant.scopes || credential.scopes || [])

    credentials = jwt_credentials_from(grant, credential)
    opts = jwt_mint_opts(credentials.subject, scopes)

    case service_account_module().mint_token(credentials, opts) do
      {:ok, token} -> {:ok, token_payload_from(token, scopes)}
      {:error, reason} -> log_jwt_mint_failure(reason)
    end
  end

  defp mint_grant_access_token(_grant, _credential), do: {:error, :unsupported_auth_mint}

  defp jwt_credentials_from(%Connect.Grant{} = grant, %Connect.Credential{} = credential) do
    %{
      client_email: grant.issuer || credential.issuer,
      private_key: normalize_private_key(grant.private_key || credential.private_key),
      private_key_id: grant.key_id || credential.key_id,
      subject: grant.subject || MapUtils.metadata_subject(grant.metadata || %{})
    }
  end

  defp normalize_private_key(private_key) when is_binary(private_key) do
    private_key
    |> String.trim()
    |> trim_wrapping_quotes()
    |> maybe_unescape_newlines()
  end

  defp normalize_private_key(private_key), do: private_key

  defp trim_wrapping_quotes(private_key) do
    if String.starts_with?(private_key, "\"") and String.ends_with?(private_key, "\"") and
         String.length(private_key) >= 2 do
      String.slice(private_key, 1, String.length(private_key) - 2)
    else
      private_key
    end
  end

  defp maybe_unescape_newlines(private_key) do
    if String.contains?(private_key, "\\n") and not String.contains?(private_key, "\n") do
      String.replace(private_key, "\\n", "\n")
    else
      private_key
    end
  end

  defp jwt_mint_opts(subject, scopes) when is_binary(subject) and subject != "",
    do: [scopes: scopes, subject: subject]

  defp jwt_mint_opts(_subject, scopes), do: [scopes: scopes]

  defp token_payload_from(token, fallback_scopes) do
    %{
      access_token: Map.get(token, :access_token),
      expires_at: Map.get(token, :expires_at),
      scopes: Scopes.normalize(Map.get(token, :scope) || fallback_scopes)
    }
  end

  defp log_jwt_mint_failure(reason) do
    Logger.warning("[JidoConnectBridge] jwt_bearer mint failed: #{inspect(reason)}")
    {:error, reason}
  end

  defp engine_update_grant_token_cache(grant, token_payload) do
    event =
      Event.new(%{grant: grant, token_payload: token_payload}, :engine,
        opts: [action: :connect_update_grant_token_cache]
      )

    case node_router_module().dispatch(event).response do
      {:ok, %{} = refreshed} -> {:ok, refreshed}
      {:error, _} = error -> error
      _ -> {:error, :unexpected_response}
    end
  end

  defp engine_oauth_redirect_uri_for(provider) do
    event =
      Event.new(%{provider: provider}, :engine, opts: [action: :connect_oauth_redirect_uri_for])

    node_router_module().dispatch(event).response
  end

  defp node_router_module,
    do: Application.get_env(:zaq, :jido_connect_bridge_node_router_module, NodeRouter)

  defp service_account_module,
    do:
      Application.get_env(
        :zaq,
        :jido_connect_bridge_service_account_module,
        ServiceAccount
      )

  defp webhook_worker_module,
    do: Application.get_env(:zaq, :jido_connect_bridge_webhook_worker_module, WebhookWorker)

  defp provider_params(params) when is_map(params),
    do: Map.drop(params, ["record", :record])

  defp oban_module,
    do: Application.get_env(:zaq, :jido_connect_bridge_oban_module, Oban)

  defp catalog_module,
    do:
      Application.get_env(
        :zaq,
        :jido_connect_bridge_catalog_module,
        Application.get_env(:zaq, :jido_connect_bridge_jido_connect_module, Jido.Connect.Catalog)
      )

  defp module_supports?(module, fun, arity)
       when is_atom(module) and is_atom(fun) and is_integer(arity) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  defp module_supports?(_module, _fun, _arity), do: false
end
