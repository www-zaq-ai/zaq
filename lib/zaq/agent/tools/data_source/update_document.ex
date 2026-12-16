defmodule Zaq.Agent.Tools.DataSource.UpdateDocument do
  @moduledoc """
  Edits, renames, or moves a loaded datasource document.

  A move can use a signed folder, an explicit provider parent ID, or a folder
  path. Channels resolves and authorizes the destination in the source connection.
  """

  @schema Zoi.object(%{
            record:
              Zaq.Contracts.Record.zoi_type(description: "Loaded datasource record to update."),
            changes:
              Zoi.object(%{
                name:
                  Zoi.string(description: "Optional updated document name/title")
                  |> Zoi.optional(),
                content:
                  Zoi.string(description: "Optional updated textual content")
                  |> Zoi.optional(),
                path:
                  Zoi.string(
                    description:
                      "Human-readable destination folder path, or / for the source root."
                  )
                  |> Zoi.optional(),
                parent_id:
                  Zoi.string(description: "Explicit destination folder ID from the provider")
                  |> Zoi.optional(),
                destination_record:
                  Zaq.Contracts.Record.zoi_type(description: "Signed destination folder record")
                  |> Zoi.optional(),
                mime_type:
                  Zoi.string(description: "Optional updated provider MIME type")
                  |> Zoi.optional()
              })
          })

  @output_schema Zoi.object(
                   %{
                     record:
                       Zaq.Contracts.Record.zoi_type(
                         description: "Updated document metadata record"
                       )
                   },
                   unrecognized_keys: :preserve
                 )

  use Zaq.Engine.Workflows.Action,
    name: "update_document",
    output_schema: @output_schema,
    description: """
    Edit, rename, or move a loaded datasource file or folder. For a move, supply one of
    changes.destination_record, changes.path, or changes.parent_id. Omit all three to
    keep the current parent. Returns the updated record.

    If a path returns destination_not_found, you may offer to create the missing folder
    when create_document is available. Wait for explicit user confirmation. Recheck
    the path before creating anything. If it is still missing, use create_document with
    kind folder, the same provider and config_id, and the returned parent parameters.
    Verify each new folder before using it as a parent or move destination.
    """,
    schema: @schema

  alias Jido.Action.Error, as: ActionError
  alias Jido.Action.Tool
  alias Zaq.Agent.Tools.{DataSourceTool, Error}
  alias Zaq.Contracts.{FolderPath, Record}
  alias Zaq.Utils.Map, as: MapUtils

  @edit_fields ~w(name content mime_type)
  @destination_fields ~w(destination_record path parent_id)

  @impl Jido.Action
  def on_before_validate_params(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  @impl Jido.Action
  def run(%{record: %Record{} = record, changes: changes}, context) when is_map(changes) do
    with {:ok, params} <- validated_changes(changes),
         {:ok, _} = result <- DataSourceTool.update_document(record, params, context) do
      result
    else
      {:error, reason} -> update_error(reason)
    end
  end

  def run(%{record: %Record{}}, _context), do: {:error, {:invalid_input, :expected_changes}}
  def run(_params, _context), do: {:error, {:invalid_input, :expected_record}}

  defp validated_changes(changes) do
    fields = @edit_fields ++ @destination_fields

    params =
      DataSourceTool.put_many_if_present(
        %{},
        Enum.map(fields, &{&1, MapUtils.metadata_value(changes, &1)})
      )

    cond do
      map_size(params) == 0 -> {:error, :changes_required}
      map_size(Map.take(params, @destination_fields)) > 1 -> {:error, :conflicting_destinations}
      not Enum.all?(params, &valid_change?/1) -> {:error, :invalid_changes}
      invalid_path?(params["path"]) -> {:error, :invalid_destination_path}
      true -> {:ok, params}
    end
  end

  defp valid_change?({"destination_record", value}), do: match?(%Record{kind: :folder}, value)

  defp valid_change?({key, value}) when key in @destination_fields,
    do: is_binary(value) and String.valid?(value) and String.trim(value) != ""

  defp valid_change?({_key, value}), do: is_binary(value)

  defp invalid_path?(nil), do: false
  defp invalid_path?(path), do: match?({:error, _}, FolderPath.segments(path))

  defp update_error(:update_outcome_uncertain) do
    {:error,
     ActionError.execution_error(
       "The document update may have completed. Refresh before retrying.",
       %{
         reason: :update_outcome_uncertain,
         retry: false
       }
     )}
  end

  defp update_error(%{code: :destination_not_found} = reason) do
    {:error,
     ActionError.execution_error("Document update stopped at a missing destination folder.", %{
       reason: reason,
       retry: false
     })}
  end

  defp update_error(reason) do
    {:error,
     ActionError.execution_error("Data source document update failed: #{Error.format(reason)}", %{
       reason: reason,
       retry: false
     })}
  end
end
