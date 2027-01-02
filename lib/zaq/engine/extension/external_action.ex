defmodule Zaq.Engine.Extension.ExternalAction do
  @moduledoc """
  Shared local callback for an Action implemented by the configured Gateway.

  The caller binds the approved target in context. The map schemas permit
  different business contracts; Engine validates the selected contract before
  sending arguments and before returning results.
  """

  alias Jido.Action.Catalog.Entry
  alias Zaq.Contracts.ExternalAction, as: Contract
  alias Zaq.Engine.Extension.{ProviderAccessFailure, ProviderFailure}
  alias Zaq.Events.TrustedContext
  alias Zaq.NodeRouter

  use Zaq.Engine.Workflows.Action,
    name: "external_action",
    description: "Invoke an authorized external Action",
    schema: Zoi.map(),
    output_schema: Zoi.map()

  @impl true
  def run(params, %{tool_entry_id: id, actor: actor} = context) do
    {source, provenance} = invocation_source(context)

    with true <- Contract.reference?(id),
         %{response: {:ok, result}} <-
           NodeRouter.dispatch(
             Contract.event(
               :execute,
               %{
                 reference: id,
                 params: params,
                 source: source,
                 provenance: provenance,
                 lineage:
                   Map.take(context, [:request_id, :run_id, :tool_call_id, :tool_invocation_path])
               },
               actor,
               skip_permissions: TrustedContext.normalize(context).skip_permissions
             )
           ) do
      {:ok, result}
    else
      %{response: {:error, reason}} -> failure(reason)
      _ -> failure(:action_not_authorized)
    end
  end

  def run(_params, _context), do: failure(:action_not_authorized)

  defp invocation_source(%{scheduled_action?: true, schedule_id: id}),
    do: {:schedule, %{schedule_id: id}}

  defp invocation_source(%{
         action_entry: %Entry{id: id},
         tool_entry_id: id,
         workflow_id: workflow_id,
         run_id: run_id,
         workflow_step_id: step_id,
         step_name: name,
         step_index: index
       }) do
    {:workflow,
     %{
       workflow_id: workflow_id,
       workflow_run_id: run_id,
       workflow_step_id: step_id,
       workflow_step_name: name,
       workflow_step_index: index
     }}
  end

  defp invocation_source(_context), do: {:agent, %{}}

  defp failure(%ProviderFailure{} = detail), do: failure(ProviderFailure.reason(detail))

  defp failure({:provider_access, _code, _missing} = reason),
    do: {:error, ProviderAccessFailure.to_action_error(reason)}

  defp failure(reason)
       when reason in [:action_not_authorized, :missing_execution_actor, :invalid_execution_actor],
       do: failure({:provider_access, :action_not_authorized, []})

  defp failure(:outcome_unknown) do
    {:error,
     %{type: :outcome_unknown, message: "Gateway Action outcome is unknown", retryable?: false}}
  end

  defp failure(_reason) do
    {:error,
     %{
       type: :external_action_failed,
       message: "Gateway Action could not complete",
       retryable?: false
     }}
  end
end
