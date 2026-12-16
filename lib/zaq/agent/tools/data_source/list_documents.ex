defmodule Zaq.Agent.Tools.DataSource.ListDocuments do
  @moduledoc """
  Lists one page of document and folder metadata from a configured data source.
  """

  alias Zaq.Agent.Tools.{DataSourceTool, Error}
  alias Zaq.Contracts.{Record, RecordPage}

  @input_schema Zoi.object(
                  %{
                    provider: Zoi.string(description: "Data source provider key") |> Zoi.min(1),
                    config_id:
                      Zoi.union(
                        [
                          Zoi.string() |> Zoi.regex(~r/^[1-9][0-9]*$/),
                          Zoi.integer() |> Zoi.positive()
                        ],
                        description: "Data source configuration ID"
                      )
                      |> Zoi.optional(),
                    scope_id:
                      Zoi.string(description: "Source scope ID, such as a Disk volume name")
                      |> Zoi.min(1)
                      |> Zoi.optional(),
                    parent_id:
                      Zoi.string(description: "Folder record ID; omit to browse the source root")
                      |> Zoi.min(1)
                      |> Zoi.optional(),
                    page_size: Zoi.integer() |> Zoi.min(1) |> Zoi.max(500) |> Zoi.optional(),
                    page_token:
                      Zoi.string(description: "Opaque cursor returned by the previous page")
                      |> Zoi.min(1)
                      |> Zoi.optional(),
                    kind:
                      Zoi.enum(["folder"], description: "Return only folders") |> Zoi.optional(),
                    include_shared: Zoi.boolean() |> Zoi.optional(),
                    include_permissions: Zoi.boolean() |> Zoi.optional()
                  },
                  unrecognized_keys: :error
                )

  @output_schema Zoi.object(
                   %{
                     records: Zoi.list(Record.zoi_type()),
                     count: Zoi.integer(description: "Number of records returned on this page"),
                     pagination:
                       Zoi.object(
                         %{
                           cursor: Zoi.string() |> Zoi.nullable(),
                           has_more?: Zoi.boolean(),
                           page_size: Zoi.integer() |> Zoi.nullable() |> Zoi.optional()
                         },
                         unrecognized_keys: :preserve
                       ),
                     stats: Zoi.map()
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "list_documents",
    schema: @input_schema,
    output_schema: @output_schema,
    description: """
    List one page of file and folder metadata. Pass a folder record's id as parent_id to
    browse it. A file's materialization_handle can be passed to DownloadDocument.
    When pagination.has_more? is true, pass pagination.cursor as page_token with the same
    listing arguments, even if the current page is empty.
    """

  @impl Jido.Action
  def run(params, _context)
      when is_map_key(params, :path) or is_map_key(params, "path") or
             is_map_key(params, :root_selector) or is_map_key(params, "root_selector") do
    listing_error("Use parent_id and scope_id for document navigation")
  end

  def run(%{provider: provider} = params, context) do
    with {:ok, filters} <- source_filters(params, context) do
      request =
        %{"filters" => listing_filters(filters, params)}
        |> DataSourceTool.merge_optional(params, [
          :config_id,
          :page_size,
          :page_token,
          :include_permissions
        ])
        |> DataSourceTool.wrap_request(provider)

      :data_source_list_files
      |> DataSourceTool.dispatch_response(request, context)
      |> list_page()
    end
  end

  defp list_page({:ok, %RecordPage{records: records} = page}) when is_list(records) do
    validate_output(Map.put(Map.from_struct(page), :count, length(records)))
  end

  defp list_page({:error, reason}) when not is_nil(reason), do: listing_error(reason)
  defp list_page(_response), do: listing_error("Unexpected document listing response")

  defp source_filters(%{parent_id: _} = params, _context) when not is_map_key(params, :scope_id),
    do: {:ok, %{}}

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
      {:ok, scopes} when is_list(scopes) -> select_scope(scopes, params[:scope_id])
      {:error, reason} -> listing_error(reason)
      _ -> listing_error("Unexpected source scope response")
    end
  end

  defp select_scope([scope], nil), do: scope_filters(scope)
  defp select_scope(_scopes, nil), do: {:ok, %{}}

  defp select_scope(scopes, scope_id) do
    case Enum.find(scopes, &match?(%{scope_id: ^scope_id}, &1)) do
      nil -> listing_error("Unknown data source scope")
      scope -> scope_filters(scope)
    end
  end

  defp scope_filters(%{filters: filters}) when is_map(filters), do: {:ok, filters}
  defp scope_filters(_scope), do: listing_error("Invalid source scope filters")

  defp listing_filters(filters, params) do
    root = Map.get(filters, "parent")

    filters =
      case params do
        %{parent_id: parent} when parent != root ->
          Map.merge(filters, %{"parent" => parent, "include_shared" => false})

        _ ->
          filters
      end

    DataSourceTool.merge_optional(filters, params, [:include_shared, :kind])
  end

  defp listing_error(reason) do
    details = if is_map(reason), do: Map.take(reason, [:code, :provider, :status]), else: %{}
    {:error, Jido.Action.Error.execution_error(Error.format(reason), details)}
  end
end
