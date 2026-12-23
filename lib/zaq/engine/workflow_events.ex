defmodule Zaq.Engine.WorkflowEvents do
  @moduledoc """
  Adapts workflow control events to the trusted Workflows API. Request
  compatibility and permission checks stay at the Engine event boundary.
  """

  alias Zaq.Accounts.{BOActor, People}
  alias Zaq.Engine.Workflows
  alias Zaq.Engine.Workflows.Audit.History
  alias Zaq.Engine.Workflows.Execution
  alias Zaq.Engine.Workflows.PersistedDriver
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.Permissions

  @review_actions ["run.approve", "run.reject"]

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
    with {:ok, reference} <- reference(request) do
      if Keyword.get(opts, :confidential) == true do
        control_confidential(event, reference)
      else
        control_review_request(event, reference)
      end
    end
  end

  defp control_confidential(event, reference) do
    with {:ok, principal} <- authenticated_principal(event),
         {:ok, execution} <- Execution.resolve_control(reference, event),
         {:ok, reviewer} <- authorize(execution, principal),
         :local <- Execution.route_control(execution, event) do
      case Workflows.control_run(execution, event.request, reviewer) do
        {:error, :no_pending_approval} -> {:error, :not_waiting}
        other -> other
      end
    else
      {:routed, response} -> response
      {:error, :invalid_execution_reference} -> {:error, {:invalid_request, event.request}}
      {:error, _reason} = error -> error
    end
  end

  defp control_review_request(
         %Event{
           actor: nil,
           request: %{action: action, run_id: id, person_id: person_id} = request,
           opts: opts
         },
         id
       )
       when action in @review_actions and not is_map_key(request, :execution_reference) do
    with {:ok, execution} <- Execution.resolve(id),
         {:ok, principal} <- principal(person_id, Keyword.get(opts, :skip_permissions)),
         {:ok, reviewer} <- authorize(execution, principal),
         {:ok, _run} = result <- Workflows.control_run(execution, request, reviewer) do
      result
    else
      {:error, reason} -> review_request_error(id, reason)
    end
  end

  defp control_review_request(_event, _reference), do: {:error, :unauthorized}

  defp review_request_error(id, reason) when reason in [:run_not_found, :no_pending_approval],
    do: {:error, {:invalid_request, %{run_id: id}}}

  defp review_request_error(_id, reason), do: {:error, reason}

  defp authenticated_principal(%Event{actor: %{provider: "bo"} = actor, opts: opts}) do
    with {:ok, _user} <- BOActor.current_user(actor) do
      if Keyword.get(opts, :skip_permissions) == true do
        principal(nil, true)
      else
        person_principal(actor)
      end
    end
  end

  defp authenticated_principal(%Event{actor: actor}), do: person_principal(actor)

  defp person_principal(actor) do
    case ExecutionActor.identity(actor) do
      {:ok, {:person, id}} -> principal(id, false)
      _invalid -> {:error, :unauthorized}
    end
  end

  defp principal(nil, true), do: {:ok, {nil, [skip_permissions: true], "admin"}}

  defp principal(id, _skip_permissions) when is_integer(id) do
    case People.get_person(id) do
      nil -> {:error, :unauthorized}
      person -> {:ok, {person, [], Integer.to_string(id)}}
    end
  end

  defp principal(_id, _skip_permissions), do: {:error, :unauthorized}

  defp authorize(execution, principal),
    do: authorize_workflow(execution.run.workflow_id, principal)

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
