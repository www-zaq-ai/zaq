defmodule Zaq.Contracts.DocumentSelection do
  @moduledoc "Shared request fields and validation for single-record and batch operations."

  alias Zaq.Contracts.Record

  @doc "Request schema for index admission."
  def index_schema do
    schema(%{
      attempt_id: Zoi.string(description: "Stable UUID for this indexing attempt"),
      image_handling:
        Zoi.string(description: "Optional PDF or Office image mode") |> Zoi.optional()
    })
  end

  @doc "Request schema for setting the direct watch state."
  def watch_schema,
    do: schema(%{watching: Zoi.boolean(description: "Desired direct watch state")})

  defp schema(fields) do
    record =
      Record.zoi_type(verify_provenance: false, metadata: [zaq_alias_content: true])

    fields
    |> Map.merge(%{record: Zoi.optional(record), records: Zoi.optional(Zoi.list(record))})
    |> Zoi.object(unrecognized_keys: :error)
    |> Zoi.refine({__MODULE__, :validate_selection, []})
  end

  @doc "Returns the selected records from a validated request."
  def records(%{record: record}), do: [record]
  def records(%{records: records}), do: records

  def validate_selection(%{record: %Record{}} = params, _opts)
      when not is_map_key(params, :records),
      do: :ok

  def validate_selection(%{records: [_ | _]} = params, _opts)
      when not is_map_key(params, :record),
      do: :ok

  def validate_selection(_params, _opts),
    do: {:error, "Provide one record or a nonempty records list"}
end
