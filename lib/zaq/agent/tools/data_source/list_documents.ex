defmodule Zaq.Agent.Tools.DataSource.ListDocuments do
  @moduledoc """
  Lists one page of document and folder metadata from a configured data source.
  """

  @output_schema Zoi.object(
                   %{
                     records:
                       Zoi.list(
                         Zaq.Contracts.Record.zoi_type(verify_provenance: false),
                         description: "Document metadata records"
                       )
                       |> Zoi.optional(),
                     count:
                       Zoi.integer(description: "Number of records returned in this page")
                       |> Zoi.optional(),
                     pagination:
                       Zoi.object(
                         %{
                           cursor: Zoi.string() |> Zoi.nullable(),
                           has_more?: Zoi.boolean(),
                           page_size: Zoi.integer() |> Zoi.nullable() |> Zoi.optional()
                         },
                         unrecognized_keys: :preserve
                       )
                       |> Zoi.optional(),
                     stats: Zoi.map() |> Zoi.optional()
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "list_documents",
    output_schema: @output_schema,
    description: """
    List one page of file and folder metadata. Browse a child by its returned folder ID.
    When pagination.has_more? is true, pass pagination.cursor as page_token with the same
    listing arguments, even if the current page is empty.
    """,
    schema: [
      provider: [type: :string, required: true, doc: "Datasource provider key"],
      path: [type: :string, doc: "Legacy provider path; use parent_id for folder navigation"],
      config_id: [type: {:or, [:string, :pos_integer]}, doc: "Data source configuration ID"],
      scope_id: [type: :string, doc: "Source scope ID, such as a Disk volume name"],
      parent_id: [type: :string, doc: "Canonical child folder ID"],
      root_selector: [type: :string, doc: "Explicit provider root for configuration browsing"],
      page_size: [type: :pos_integer, doc: "Requested page size, up to 500"],
      page_token: [type: :string, doc: "Opaque cursor returned by the previous page"],
      kind: [type: {:in, ["folder"]}, doc: "Set to folder to return directory entries only"],
      include_shared: [type: :boolean, doc: "Control shared item inclusion where supported"],
      include_permissions: [type: :boolean, doc: "Request permission metadata"]
    ]

  alias Zaq.Agent.Tools.DataSourceTool
  alias Zaq.Agent.Tools.Error
  alias Zaq.Contracts.{Record, RecordPage}
  alias Zaq.Utils.Map, as: MapUtils

  @impl Jido.Action

  def run(%{provider: provider} = params, context) do
    with :ok <- validate_navigation(params),
         {:ok, navigation} <- navigation_params(params, context) do
      request =
        navigation
        |> DataSourceTool.merge_optional(params, [
          :config_id,
          :page_size,
          :page_token,
          :include_permissions
        ])
        |> DataSourceTool.wrap_request(provider)

      list_page(request, context, params)
    end
  end

  defp list_page(request, context, %{path: _path}) do
    DataSourceTool.dispatch(
      :data_source_list_files,
      request,
      context,
      "Data source document listing failed",
      &on_ok/1
    )
  end

  defp list_page(request, context, _params) do
    case DataSourceTool.dispatch_response(:data_source_list_files, request, context) do
      {:ok, %{records: records} = page} ->
        records = if is_list(records), do: records, else: []
        stats = Map.get(page, :stats) || %{}
        stats = Map.put(stats, :returned, stats[:returned] || length(records))

        page
        |> Map.put(:stats, stats)
        |> Map.put(:records, Enum.filter(records, &is_struct(&1, Record)))
        |> on_ok()

      {:error, nil} ->
        {:error, Jido.Action.Error.execution_error("Document listing failed", %{reason: nil})}

      {:error, reason} ->
        details = if is_map(reason), do: Map.take(reason, [:code, :provider, :status]), else: %{}
        {:error, Jido.Action.Error.execution_error(Error.format(reason), details)}

      _ ->
        {:error,
         Jido.Action.Error.execution_error("Unexpected document listing response", %{
           reason: :unexpected_response
         })}
    end
  end

  defp validate_navigation(params) do
    locators = Enum.filter([:path, :parent_id, :root_selector], &Map.has_key?(params, &1))
    page_size = params[:page_size]

    cond do
      length(locators) > 1 ->
        {:error, "Use only one of path, parent_id, or root_selector"}

      Map.has_key?(params, :root_selector) and Map.has_key?(params, :scope_id) ->
        {:error, "Use either root_selector or scope_id"}

      Enum.any?([:parent_id, :root_selector, :scope_id], &(params[&1] == "")) ->
        {:error, "Folder, root, and scope identifiers must not be empty"}

      page_size != nil and (not is_integer(page_size) or page_size not in 1..500) ->
        {:error, "page_size must be between 1 and 500"}

      true ->
        :ok
    end
  end

  defp navigation_params(%{path: path} = params, _context) do
    filters = DataSourceTool.merge_optional(%{}, params, [:kind, :include_shared])
    request = DataSourceTool.merge_optional(%{"path" => path}, params, [:scope_id])

    {:ok, if(map_size(filters) == 0, do: request, else: Map.put(request, "filters", filters))}
  end

  defp navigation_params(%{root_selector: root} = params, _context) do
    filters = %{
      "parent" => root,
      "trashed" => false,
      "include_shared" => true,
      "all_drives" => true
    }

    {:ok, %{"root_selector" => root, "filters" => listing_filters(filters, params)}}
  end

  defp navigation_params(params, context) do
    with {:ok, filters} <- source_filters(params, context) do
      {:ok, %{"filters" => listing_filters(filters, params)}}
    end
  end

  defp source_filters(%{provider: provider} = params, context) do
    request =
      %{}
      |> DataSourceTool.merge_optional(params, [:config_id])
      |> DataSourceTool.wrap_request(provider)

    discovery_context = Map.drop(context, [:actor, "actor", :skip_permissions])

    case DataSourceTool.dispatch_response(
           :data_source_list_source_scopes,
           request,
           discovery_context
         ) do
      {:ok, scopes} when is_list(scopes) ->
        select_scope(scopes, params[:scope_id])

      {:ok, _} ->
        {:error, "Unexpected source scope response"}

      response ->
        DataSourceTool.format_response(response, "Could not resolve source scopes", &{:ok, &1})
    end
  end

  defp select_scope([scope], nil), do: {:ok, scope_filters(scope)}
  defp select_scope(_scopes, nil), do: {:ok, %{}}

  defp select_scope(scopes, scope_id) do
    case Enum.find(scopes, &(MapUtils.metadata_value(&1, :scope_id) == scope_id)) do
      nil -> {:error, "Unknown data source scope"}
      scope -> {:ok, scope_filters(scope)}
    end
  end

  defp scope_filters(scope) do
    case MapUtils.metadata_value(scope, :filters) do
      filters when is_map(filters) ->
        filters

      _ ->
        case MapUtils.metadata_value(scope, :scope_id) do
          scope_id when is_binary(scope_id) -> %{"parent" => scope_id}
          _ -> %{}
        end
    end
  end

  defp listing_filters(filters, params) do
    root = Map.get(filters, "parent")

    filters =
      case params do
        %{parent_id: parent} when parent != root ->
          Map.merge(filters, %{"parent" => parent, "include_shared" => false})

        %{kind: "folder"} ->
          Map.put_new(filters, "parent", nil)

        _ ->
          filters
      end

    DataSourceTool.merge_optional(filters, params, [:include_shared, :kind])
  end

  defp on_ok(%RecordPage{} = page) do
    page |> Map.from_struct() |> on_ok()
  end

  defp on_ok(%{records: records} = payload) when is_list(records) do
    payload =
      case payload do
        %{pagination: pagination} when is_map(pagination) ->
          cursor = Map.get(pagination, :cursor)

          pagination =
            pagination
            |> Map.put_new(:cursor, nil)
            |> Map.put_new(:has_more?, is_binary(cursor) and cursor != "")

          %{payload | pagination: pagination}

        _ ->
          payload
      end

    {:ok, Map.put_new(payload, :count, length(records))}
  end

  defp on_ok(payload), do: {:ok, payload}
end
