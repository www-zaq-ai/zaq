defmodule Zaq.Engine.WorkflowEvents do
  @moduledoc """
  Authorizes confidential workflow controls and routes them to the owning Engine.
  """

  alias Zaq.Accounts.{BOActor, People, Person}
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.PersistedDriver
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Permissions

  @doc "Answers an internal confidential read-only probe for an exact live attempt."
  def owner(%Event{request: %{run_id: id, attempt: attempt}, opts: opts})
      when is_binary(id) and is_binary(attempt) do
    if Keyword.get(opts, :confidential) == true and
         PersistedDriver.local_driver(%{id: id, execution_attempt: attempt}) do
      {:ok, node()}
    else
      {:error, :execution_unavailable}
    end
  end

  def owner(_event), do: {:error, :invalid_request}

  @doc "Reads independent workflow evidence without resolving an execution owner."
  def audit(%Event{request: %{run_id: run_id}, opts: opts} = event) do
    with true <- Keyword.get(opts, :confidential) == true,
         {:ok, principal} <- authenticated_principal(event),
         {:ok, workflow_id} <- History.workflow_id(run_id),
         {:ok, _reviewer} <- authorize_workflow(workflow_id, principal) do
      {:ok, History.list(run_id, workflow_id)}
    else
      false -> {:error, :unauthorized}
      {:error, _reason} = error -> error
    end
  end

  def audit(_event), do: {:error, :invalid_request}

  @doc "Authorizes and dispatches a workflow control request."
  def control(%Event{request: request, opts: opts} = event) do
    with true <- Keyword.get(opts, :confidential) == true,
         {:ok, reference} <- reference(request),
         {:ok, principal} <- authenticated_principal(event),
         {:ok, execution} <- Execution.resolve_control(reference, event),
         {:ok, reviewer} <- authorize_workflow(execution.run.workflow_id, principal),
         :local <- Execution.route_control(execution, event) do
      Workflows.control_run(execution, request, reviewer)
    else
      false -> {:error, :unauthorized}
      {:routed, response} -> response
      {:error, :invalid_execution_reference} -> {:error, {:invalid_request, request}}
      {:error, _reason} = error -> error
    end
  end

  defp authenticated_principal(%Event{actor: %{provider: "bo"} = actor, opts: opts}) do
    with {:ok, _user} <- BOActor.current_user(actor) do
      if Keyword.get(opts, :skip_permissions) == true do
        {:ok, {nil, [skip_permissions: true], "admin"}}
      else
        person_principal(actor)
      end
    end
  end

  defp authenticated_principal(%Event{actor: actor}), do: person_principal(actor)

  defp person_principal(actor) do
    with {:ok, {:person, id}} <- ExecutionActor.identity(actor),
         %Person{} = person <- People.get_person(id) do
      {:ok, {person, [], Integer.to_string(id)}}
    else
      _invalid -> {:error, :unauthorized}
    end
  end

  defp authorize_workflow(workflow_id, {person, opts, reviewer}) do
    resource = {"workflow", workflow_id}

    if Permissions.can?(person, :run, resource, opts) do
      {:ok, reviewer}
    else
      {:error, :unauthorized}
    end
  end

  defp reference(%{execution_reference: reference}), do: {:ok, reference}
  defp reference(%{run_id: id}) when is_binary(id), do: {:ok, id}
  defp reference(request), do: {:error, {:invalid_request, request}}
end
