defmodule Zaq.Engine.Workflows.Execution do
  @moduledoc """
  Trusted execution dependencies shared by the driver and its instrumented DAG.

  Runtime handles are carried in node context, never in the authored graph,
  source event or results.
  """

  alias Zaq.Engine.Workflows.Audit
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.EphemeralDriver
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.PersistedDriver

  @enforce_keys [:driver, :store, :audit]
  defstruct [:driver, :store, :audit]

  def persisted(run_id, destination \\ "database") do
    %__MODULE__{
      driver: %PersistedDriver{},
      store: %DatabaseState{run_id: run_id},
      audit: audit(destination)
    }
  end

  defp audit("database"), do: %Audit.Database{}
  defp audit("none"), do: %Audit.None{}

  def driver(%{execution_reference: nil} = run), do: persisted(run.id).driver
  def driver(%{execution_reference: reference}), do: %EphemeralDriver{reference: reference}

  def mode(%{execution_reference: nil}), do: :persisted
  def mode(%{execution_reference: _reference}), do: :ephemeral

  def validate_options(run, opts) do
    mode = mode(run)

    case Keyword.get(opts, :mode, mode) do
      ^mode -> validate_pinned_destination(run.audit_destination, opts)
      _requested -> {:error, :execution_mode_conflict}
    end
  end

  def audit_destination(:persisted, opts) do
    case Keyword.get(opts, :audit_destination, :database) do
      :database -> {:ok, "database"}
      :none -> {:ok, "none"}
      other -> {:error, {:unsupported_audit_destination, other}}
    end
  end

  def audit_destination(:ephemeral, opts) do
    case Keyword.get(opts, :audit_destination, :none) do
      :none -> {:ok, "none"}
      other -> {:error, {:unsupported_audit_destination, other}}
    end
  end

  defp validate_pinned_destination(destination, opts) do
    case Keyword.fetch(opts, :audit_destination) do
      :error -> :ok
      {:ok, :database} when destination == "database" -> :ok
      {:ok, :none} when destination == "none" -> :ok
      {:ok, _other} -> {:error, :audit_destination_conflict}
    end
  end

  def from_context(%{workflow_execution: %__MODULE__{} = execution}, _run_id), do: execution
  def from_context(_context, run_id), do: persisted(run_id)

  def map_over_limit(%__MODULE__{store: store}) do
    store
    |> ExecutionStore.steps()
    |> Enum.find_value(fn
      %{step_name: name, errors: %{"code" => "map_over_limit"} = errors} ->
        {name, errors["count"], errors["cap"]}

      _step ->
        nil
    end)
  end
end
