defmodule Zaq.Engine.ActionSchedules.Worker do
  @moduledoc """
  Oban worker that executes a previously scheduled action.

  Checks current authorization before restoring the caller context and executing
  the target through `Zaq.Agent.Tools.ActionContract`.
  """

  use Oban.Worker, queue: :scheduled_actions, max_attempts: 3

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Engine.ActionSchedules

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{
          "schedule_id" => schedule_id,
          "action_key" => action_key,
          "params" => params,
          "actor" => actor
        }
      })
      when is_map(params) do
    case ActionSchedules.authorize_action(action_key, actor) do
      {:ok, module, actor} ->
        ActionContract.execute(module, params, %{
          actor: actor,
          schedule_id: schedule_id,
          scheduled_action?: true
        })

      {:error, :action_not_authorized} = error ->
        {:cancel, error}

      {:error, {:unknown_action, _}} = error ->
        {:cancel, error}

      {:error, _} = error ->
        error
    end
  end

  def perform(%Oban.Job{args: %{"schedule_id" => schedule_id}}),
    do: {:cancel, {:error, {:invalid_params, schedule_id}}}

  def perform(%Oban.Job{}), do: {:cancel, {:error, {:invalid_params, nil}}}
end
