defmodule Zaq.Engine.ActionSchedules.Worker do
  @moduledoc """
  Oban worker that executes a previously scheduled action.

  Checks current authorization before restoring the caller context and executing
  the target through `Zaq.Agent.Tools.ActionContract`.
  """

  use Oban.Worker, queue: :scheduled_actions, max_attempts: 3

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Engine.ActionSchedules
  alias Zaq.System.SecretConfig

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"schedule_id" => schedule_id, "action_key" => key} = args} = job) do
    with {:ok, actor} <- restore_actor(job),
         {:ok, action, actor} <- ActionSchedules.authorize_action(key, actor),
         {:ok, params} <- restore_params(args, ActionContract.confidential?(action)),
         :ok <- ActionSchedules.claim_provider_job(job) do
      ActionContract.execute(action, params, %{
        actor: actor,
        schedule_id: schedule_id,
        scheduled_action?: true
      })
    else
      {:snooze, _} = not_due ->
        not_due

      {:cancel, _} = cancelled ->
        cancelled

      :invalid_job ->
        {:cancel, {:error, {:invalid_params, schedule_id}}}

      {:error, :invalid_confidential_params} = error ->
        {:cancel, error}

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

  defp restore_actor(%Oban.Job{meta: %{"provider_owner" => owner}}) when is_binary(owner),
    do: {:ok, %{kind: :system, subject: owner}}

  defp restore_actor(%Oban.Job{args: %{"actor" => actor, "params" => params}})
       when is_map(params),
       do: {:ok, actor}

  defp restore_actor(%Oban.Job{args: %{"actor" => actor, "encrypted_params" => params}})
       when is_binary(params),
       do: {:ok, actor}

  defp restore_actor(_job), do: :invalid_job

  defp restore_params(%{"params" => params}, false) when is_map(params), do: {:ok, params}

  defp restore_params(%{"encrypted_params" => ciphertext}, true) when is_binary(ciphertext) do
    with {:ok, json} <- SecretConfig.decrypt_strict(ciphertext),
         {:ok, params} when is_map(params) <- Jason.decode(json) do
      {:ok, params}
    else
      _ -> {:error, :invalid_confidential_params}
    end
  end

  defp restore_params(_args, true), do: {:error, :invalid_confidential_params}
  defp restore_params(_args, false), do: :invalid_job
end
