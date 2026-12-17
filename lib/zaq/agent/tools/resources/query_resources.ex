defmodule Zaq.Agent.Tools.Resources.QueryResources do
  @moduledoc """
  Queries allowlisted Ecto resources for agents and workflows.

  `Zaq.Agent.Tools.Resources.Registry` defines the resource types and field
  allowlists used by the tool definition, `mode: "describe"`, and query validation.
  Omit `fields` to return all allowlisted output fields for resources the caller
  can read. Data source connectors are `channel_config` resources with `kind: "data_source"`.
  """

  alias Jido.Action.Tool
  alias Jido.AI.Error
  alias Zaq.Agent.Tools.Resources.Query
  alias Zaq.Agent.Tools.Resources.Registry

  @resource_names Registry.keys()
  @field_guidance Enum.map_join(Registry.describe_all(), "\n", fn resource ->
                    Enum.join(
                      [
                        "#{resource.resource_type}: fields=#{Enum.join(resource.fields, ", ")}",
                        "filters=#{Enum.join(resource.filter_fields, ", ")}",
                        "query searches=#{Enum.join(resource.search_fields, ", ")}",
                        "sort_by=#{Enum.join(resource.sort_fields, ", ")}"
                      ],
                      "; "
                    )
                  end)

  @schema Zoi.object(%{
            mode:
              Zoi.enum(["describe", "query"],
                description:
                  "Use describe to discover fields, or query to get/list/search resources. Defaults to query."
              )
              |> Zoi.default("query"),
            resource_type:
              Zoi.enum(@resource_names,
                description:
                  "Resource type. Use channel_config with filter kind=data_source for data source connector configs. Optional only for mode=describe."
              )
              |> Zoi.optional(),
            id:
              Zoi.union([Zoi.string(), Zoi.integer()],
                description: "Optional resource id. When present, the tool runs in get mode."
              )
              |> Zoi.optional(),
            query:
              Zoi.string(
                description:
                  "Optional free-text search across the resource's search_fields. Use mode=describe to inspect them."
              )
              |> Zoi.optional(),
            filters:
              Zoi.map(Zoi.string(), Zoi.any(),
                description:
                  "Optional exact filters. Keys must be listed in the resource's filter_fields."
              )
              |> Zoi.default(%{}),
            fields:
              Zoi.list(Zoi.string(),
                description:
                  "Omit to return all allowlisted output fields. Specify only when you need specific fields from the resource's field list."
              )
              |> Zoi.default([]),
            sort_by:
              Zoi.string(description: "Optional sort field listed in the resource's sort_fields.")
              |> Zoi.optional(),
            sort_dir:
              Zoi.enum(["asc", "desc"], description: "Sort direction. Defaults to asc.")
              |> Zoi.default("asc"),
            limit:
              Zoi.integer(
                description: "Maximum rows to return. Defaults to 20 and is capped per resource."
              )
              |> Zoi.default(20),
            offset:
              Zoi.integer(description: "Zero-based pagination offset. Defaults to 0.")
              |> Zoi.default(0)
          })

  @resource_descriptor_schema Zoi.object(%{
                                resource_type: Zoi.string(),
                                public: Zoi.boolean(),
                                fields: Zoi.list(Zoi.string()),
                                search_fields: Zoi.list(Zoi.string()),
                                filter_fields: Zoi.list(Zoi.string()),
                                sort_fields: Zoi.list(Zoi.string()),
                                default_sort: Zoi.string(),
                                max_limit: Zoi.integer()
                              })

  @output_schema Zoi.object(%{
                   mode: Zoi.string(description: "describe, get, or query."),
                   resource_type: Zoi.string() |> Zoi.nullable(),
                   resources: Zoi.list(Zoi.map()),
                   resource: Zoi.map() |> Zoi.nullable(),
                   found: Zoi.boolean(),
                   count: Zoi.integer(),
                   total_count: Zoi.integer(),
                   limit: Zoi.integer(),
                   offset: Zoi.integer(),
                   descriptions: Zoi.list(@resource_descriptor_schema)
                 })

  use Zaq.Engine.Workflows.Action,
    name: "query_resources",
    description: """
    Query allowlisted ZAQ resources: #{Enum.join(@resource_names, ", ")}.
    Query mode is the default. Pass id to get one resource, or use query, filters, sort_by, limit and offset to list or search.
    Omit fields to return all allowlisted output fields. Specify fields only when you need specific columns and know their names.
    List data source connectors: {"resource_type":"channel_config","filters":{"kind":"data_source"}}
    Use mode=describe for field lists and access policy. Private reads require permissions or explicit skip_permissions.

    Supported fields by resource:
    #{@field_guidance}
    """,
    schema: @schema,
    output_schema: @output_schema

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params) do
    {:ok, Tool.convert_params_using_schema(params, schema())}
  end

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def on_after_validate_params(%{mode: "query", resource_type: resource_type} = params) do
    with {:ok, descriptor} <- Registry.get(resource_type) do
      case Query.validate_fields(descriptor, params) do
        :ok ->
          {:ok, params}

        {:error, {reason, invalid}}
        when reason in [:unsupported_field, :unsupported_filter, :unsupported_sort] ->
          {:error, field_validation_error(Registry.describe(descriptor), reason, invalid)}

        {:error, _reason} = error ->
          error
      end
    end
  end

  def on_after_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(%{mode: "describe", resource_type: resource_type}, _context)
      when is_binary(resource_type) do
    with {:ok, descriptor} <- Registry.get(resource_type) do
      {:ok, describe_response(resource_type, [Registry.describe(descriptor)])}
    end
  end

  def run(%{mode: "describe"}, _context) do
    {:ok, describe_response(nil, Registry.describe_all())}
  end

  def run(%{mode: "query", resource_type: resource_type} = params, context)
      when is_binary(resource_type) do
    with {:ok, descriptor} <- Registry.get(resource_type) do
      Query.run(descriptor, params, context)
    end
  end

  def run(%{mode: "query"}, _context), do: {:error, :resource_type_required}

  defp field_validation_error(resource, reason, invalid) do
    {parameter, allowed, hint} =
      case reason do
        :unsupported_field ->
          {"fields", resource.fields, "Omit fields to return all allowlisted output fields."}

        :unsupported_filter ->
          {"filters", resource.filter_fields, "Use only the listed filter keys."}

        :unsupported_sort ->
          {"sort_by", resource.sort_fields, "Choose a listed sort_by field or omit it."}
      end

    Error.error_envelope(:validation, "Unsupported field names in #{parameter}", %{
      resource_type: resource.resource_type,
      parameter: parameter,
      invalid: invalid,
      allowed: allowed,
      hint: hint
    })
  end

  defp describe_response(resource_type, descriptions) do
    %{
      mode: "describe",
      resource_type: resource_type,
      descriptions: descriptions,
      resources: [],
      resource: nil,
      found: descriptions != [],
      count: length(descriptions),
      total_count: length(descriptions),
      limit: length(descriptions),
      offset: 0
    }
  end
end
