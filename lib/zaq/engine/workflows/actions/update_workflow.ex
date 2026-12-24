defmodule Zaq.Engine.Workflows.Actions.UpdateWorkflow do
  @moduledoc """
  Updates a workflow definition against the revision observed by the caller.
  Callers own authorization and tool selection.
  """

  alias Zaq.Contracts.WorkflowUpdate

  @schema WorkflowUpdate.input_schema()
  @output_schema WorkflowUpdate.output_schema()

  use Zaq.Engine.Workflows.Action,
    name: "update_workflow",
    description: "Update an existing workflow using its current definition revision",
    schema: @schema,
    output_schema: @output_schema

  alias Jido.Action.Error
  alias Zaq.Engine.Workflows

  @supported_fields ~w(name description nodes edges)

  @impl Jido.Action
  def on_before_validate_params(params) do
    case parse_input(params) do
      {:ok, _input} -> {:ok, params}
      {:error, {:validation, fields}} -> validation_error(fields)
    end
  end

  @impl Jido.Action
  def run(params, _context) do
    with {:ok, %{workflow_id: id, expected_revision: revision, updates: updates}} <-
           parse_input(params),
         {:ok, id} <- cast_id(id),
         :ok <- validate_fields(updates),
         {:ok, workflow} <- Workflows.update_workflow(id, updates, expected_revision: revision) do
      {:ok, %{workflow: Workflows.workflow_definition(workflow)}}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        fields = Ecto.Changeset.traverse_errors(changeset, &format_error/1)
        validation_error(fields)

      {:error, :not_found} ->
        {:error, Error.execution_error("Workflow not found.", %{code: :not_found})}

      {:error, :conflict} ->
        {:error,
         Error.execution_error("Workflow changed since you opened it.", %{code: :conflict})}

      {:error, {:validation, fields}} ->
        validation_error(fields)
    end
  end

  defp parse_input(params) do
    case Zoi.parse(@schema, params) do
      {:ok, input} ->
        {:ok, input}

      {:error, errors} ->
        fields = Enum.group_by(errors, &List.first(&1.path, :params), & &1.message)
        {:error, {:validation, fields}}
    end
  end

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:validation, %{workflow_id: ["must be a UUID"]}}}
    end
  end

  defp validate_fields(updates) do
    if map_size(updates) > 0 and Enum.all?(Map.keys(updates), &(&1 in @supported_fields)) do
      :ok
    else
      {:error, {:validation, %{updates: ["must contain only name, description, nodes or edges"]}}}
    end
  end

  defp validation_error(fields) do
    {:error,
     Error.validation_error("Invalid workflow update.", %{code: :validation, fields: fields})}
  end

  defp format_error({message, opts}) do
    case Keyword.fetch(opts, :reason) do
      {:ok, reason} ->
        "#{message}: #{inspect(reason)}"

      :error ->
        Enum.reduce(opts, message, fn {key, value}, text ->
          String.replace(text, "%{#{key}}", inspect(value))
        end)
    end
  end
end
