defmodule Zaq.Engine.Workflows.Execution do
  @moduledoc """
  Trusted execution dependencies shared by the driver and its instrumented DAG.

  Runtime handles are carried in node context, never in the authored graph,
  source event or results.
  """

  alias Zaq.Engine.Workflows.Audit
  alias Zaq.Engine.Workflows.DatabaseState
  alias Zaq.Engine.Workflows.EphemeralDriver
  alias Zaq.Engine.Workflows.EphemeralState
  alias Zaq.Engine.Workflows.ExecutionStore
  alias Zaq.Engine.Workflows.Invocation
  alias Zaq.Engine.Workflows.PersistedDriver
  alias Zaq.Engine.Workflows.WorkflowRun
  alias Zaq.Event

  @enforce_keys [:driver, :store, :audit]
  defstruct [:driver, :store, :audit, :run, invocation: %Invocation{}]

  @type t :: %__MODULE__{}
  @type run_reference :: WorkflowRun.t() | binary() | {node(), binary(), binary()}

  def persisted(run_id, destination, attempt, invocation \\ %Invocation{}) do
    %__MODULE__{
      driver: %PersistedDriver{},
      store: %DatabaseState{run_id: run_id, attempt: attempt, invocation: invocation},
      audit: audit(destination),
      invocation: invocation
    }
  end

  @doc "Resolves the current run and its pinned execution dependencies on the owning Engine."
  def resolve(%WorkflowRun{execution_reference: nil, id: id} = prepared) do
    with {:ok, execution} <- resolve(id) do
      run = %{
        execution.run
        | source_event: prepared.source_event,
          prepared_dag: prepared.prepared_dag,
          prepared_dag_config: prepared.prepared_dag_config,
          prepared_dag_attempt: prepared.prepared_dag_attempt,
          prepared_dag_deadline_ms: prepared.prepared_dag_deadline_ms
      }

      {:ok, %{execution | run: run}}
    end
  end

  def resolve(%WorkflowRun{execution_reference: reference}), do: resolve(reference)

  def resolve(run_id) when is_binary(run_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(run_id),
         {:ok, run} <- ExecutionStore.fetch_run(%DatabaseState{run_id: uuid}) do
      {:ok, %{persisted(run.id, run.audit_destination, run.execution_attempt) | run: run}}
    else
      :error -> {:error, :run_not_found}
      {:error, _reason} = error -> error
    end
  end

  def resolve({_owner, _id, _incarnation} = reference) do
    store = %EphemeralState{reference: reference}

    with {:ok, run} <- ExecutionStore.fetch_run(store) do
      {:ok, %{ephemeral(run, store) | run: run}}
    end
  end

  def resolve(_reference), do: {:error, :invalid_execution_reference}

  @doc "Builds the dependencies for an ephemeral owner or a control addressed to it."
  def ephemeral(run, %EphemeralState{} = store) do
    %__MODULE__{
      driver: %EphemeralDriver{reference: run.execution_reference},
      store: %{store | reference: run.execution_reference},
      audit: audit(run.audit_destination)
    }
  end

  @doc "Resolves a control on its exact owner when its reference identifies a node."
  def resolve_control({owner, id, incarnation}, event)
      when is_atom(owner) and not is_nil(owner) and is_binary(id) and is_binary(incarnation) and
             owner != node(),
      do: dispatch_control(event, owner, event.opts)

  def resolve_control(reference, %Event{opts: opts}) do
    with {:ok, execution} <- resolve(reference) do
      case Keyword.fetch(opts, :expected_workflow_attempt) do
        {:ok, attempt} when attempt != execution.run.execution_attempt ->
          {:error, :stale_workflow_attempt}

        _current ->
          {:ok, execution}
      end
    end
  end

  @doc "Routes durable pause and cancellation to the node currently driving that attempt."
  def route_control(
        %__MODULE__{
          run: %{status: "running", execution_attempt: attempt} = run,
          driver: %PersistedDriver{}
        },
        %Event{request: %{action: action}} = event
      )
      when is_binary(attempt) and action in ["run.pause", "run.cancel"] do
    if PersistedDriver.local_driver(run), do: :local, else: locate_and_route(run, event)
  end

  def route_control(_execution, _event), do: :local

  defp locate_and_route(run, event) do
    if targeted?(event) do
      {:error, :execution_unavailable}
    else
      case PersistedDriver.locate_node(run, router()) do
        {:ok, owner} ->
          opts = Keyword.put(event.opts, :expected_workflow_attempt, run.execution_attempt)
          dispatch_control(event, owner, opts)

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp dispatch_control(event, owner, opts) do
    if targeted?(event) do
      {:error, :execution_unavailable}
    else
      routed =
        Event.new(event.request, :engine,
          actor: event.actor,
          trace_id: event.trace_id,
          target_node: Atom.to_string(owner),
          opts: Keyword.put(opts, :action, :workflow)
        )

      case router().dispatch(routed).response do
        {:error, {:service_unavailable, :engine}} -> {:error, :execution_unavailable}
        {:error, {:rpc_failed, _node, _reason}} -> {:error, :execution_unavailable}
        response -> {:routed, response}
      end
    end
  end

  defp targeted?(event) do
    match?(
      %{target_node: target} when not is_nil(target),
      event.next_hop || List.last(event.hops)
    )
  end

  defp router, do: Application.get_env(:zaq, :node_router, Zaq.NodeRouter)

  defp audit("database"), do: %Audit.Database{}
  defp audit("none"), do: %Audit.None{}

  @doc "Checks whether the given run status allows a lifecycle operation."
  def check_transition(:start, "pending"), do: :ok
  def check_transition(:start, status), do: {:error, {:invalid_run_status, status}}
  def check_transition(:resume, "paused"), do: :ok
  def check_transition(:resume, _status), do: {:error, :not_paused}
  def check_transition(:pause, "running"), do: :ok
  def check_transition(:pause, _status), do: {:error, :not_running}

  def check_transition(:cancel, status)
      when status in ["pending", "running", "waiting", "paused"], do: :ok

  def check_transition(:cancel, _status), do: {:error, :already_finished}

  def mode(%{execution_reference: nil}), do: :persisted
  def mode(%{execution_reference: _reference}), do: :ephemeral

  def validate_options(run, opts) do
    mode = mode(run)

    case Keyword.get(opts, :mode, mode) do
      ^mode -> validate_pinned_destination(run.audit_destination, opts)
      _requested -> {:error, :execution_mode_conflict}
    end
  end

  def audit_destination(:persisted, opts), do: select_audit(opts, :database)

  def audit_destination(:ephemeral, opts), do: select_audit(opts, :none)
  def audit_destination(mode, _opts), do: {:error, {:invalid_execution_mode, mode}}

  defp select_audit(opts, default) do
    case Keyword.get(opts, :audit_destination, default) do
      :database -> {:ok, "database"}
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

  def from_context(%{workflow_execution: %__MODULE__{} = execution}), do: execution

  def from_context(_context),
    do: raise(ArgumentError, "saved workflow step requires an execution context")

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
