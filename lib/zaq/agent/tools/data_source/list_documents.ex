defmodule Zaq.Agent.Tools.DataSource.ListDocuments do
  @moduledoc """
  Lists one page of document metadata for a data source path. Use `/` for the
  selected root and pass the returned cursor to continue the same listing.

  Delegates to Channels through `NodeRouter.dispatch/1`.
  """

  @output_schema Zoi.object(
                   %{
                     records:
                       Zoi.list(
                         Zaq.Contracts.Record.zoi_type(),
                         description: "Document metadata records"
                       )
                       |> Zoi.optional(),
                     count:
                       Zoi.integer(description: "Number of records returned") |> Zoi.optional(),
                     resource_type:
                       Zoi.any(description: "Type of records listed") |> Zoi.optional(),
                     pagination:
                       Zoi.map(description: "Page cursor and continuation metadata")
                       |> Zoi.optional(),
                     stats: Zoi.map(description: "Provider page statistics") |> Zoi.optional()
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "list_documents",
    output_schema: @output_schema,
    description: """
    List documents from a specific datasource provider path.
    Returns metadata records only.
    """,
    schema: [
      provider: [type: :string, required: true, doc: "Datasource provider key"],
      path: [type: :string, required: true, doc: "Provider path to list"],
      config_id: [
        type: {:or, [:string, :pos_integer]},
        required: false,
        doc:
          "Positive connection ID as an integer or decimal string. Omit to resolve automatically."
      ],
      scope_id: [type: :string, required: false, doc: "Optional provider source scope id"],
      filters: [
        type: {:map, :any, :any},
        required: false,
        doc: "Provider-neutral listing filters"
      ],
      include_permissions: [type: :boolean, required: false, doc: "Include permission metadata"],
      page_size: [
        type: :pos_integer,
        required: false,
        doc: "Page size, subject to provider limits"
      ],
      cursor: [type: :string, required: false, doc: "Cursor returned by a previous page"]
    ]

  alias Jido.Action.{Error, Tool}
  alias Zaq.Agent.Tools.DataSourceTool
  alias Zaq.Contracts.RecordPage

  @error_prefix "Data source document listing failed"
  @max_config_id 9_223_372_036_854_775_807

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def on_after_validate_params(%{path: path} = params) do
    cond do
      String.trim(path) == "" ->
        {:error, Error.validation_error("path must identify a provider folder or root")}

      Map.has_key?(params, :config_id) and not valid_config_id?(params.config_id) ->
        {:error, Error.validation_error("config_id must be a positive connection ID")}

      true ->
        {:ok, params}
    end
  end

  defp valid_config_id?(id) when is_integer(id), do: id > 0 and id <= @max_config_id

  defp valid_config_id?(id) when is_binary(id) do
    digits = String.trim_leading(id, "0")

    byte_size(digits) <= 19 and Regex.match?(~r/\A[1-9][0-9]*\z/, digits) and
      valid_config_id?(String.to_integer(digits))
  end

  defp valid_config_id?(_id), do: false

  @impl Jido.Action
  def run(%{provider: provider, path: path} = params, context) do
    request =
      %{"path" => path}
      |> DataSourceTool.merge_optional(params, [
        :config_id,
        :scope_id,
        :filters,
        :include_permissions,
        :page_size
      ])
      |> DataSourceTool.put_if_present("page_token", Map.get(params, :cursor))
      |> DataSourceTool.wrap_request(provider)

    :data_source_list_files
    |> DataSourceTool.dispatch_response(request, context)
    |> format_response(context)
  end

  defp format_response(response, %{preserve_listing_errors?: true}) do
    case response do
      {:ok, %RecordPage{} = page} -> on_ok(page)
      {:error, reason} -> listing_error(reason)
      _other -> listing_error(:invalid_listing_response)
    end
  end

  defp format_response(response, _context),
    do: DataSourceTool.format_response(response, @error_prefix, &on_ok/1)

  defp listing_error(reason) do
    {:error, Error.execution_error(@error_prefix, %{data_source_listing_error: reason})}
  end

  defp on_ok(%{records: records} = payload) when is_list(records) do
    {:ok, Map.put_new(payload, :count, length(records))}
  end

  defp on_ok(payload), do: {:ok, payload}
end
