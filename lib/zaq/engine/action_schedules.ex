defmodule Zaq.Engine.ActionSchedules do
  @moduledoc """
  Engine-owned scheduler for one-off action execution backed by Oban.

  Schedules are tracked under the requesting Back Office user. Only that user
  can replace a pending schedule with the same `schedule_id`.
  """

  import Ecto.Query

  alias Oban.Job
  alias Zaq.Accounts.BOActor
  alias Zaq.Accounts.People
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Event
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo

  @queue :scheduled_actions

  @type attrs :: %{
          required(:schedule_id) => String.t(),
          required(:action_key) => String.t(),
          required(:params) => map(),
          required(:scheduled_at) => DateTime.t()
        }

  @doc """
  Creates or updates a pending scheduled action.

  The trusted actor supplies both the configured agent's tool grants and the
  requesting user's job ownership. The target's input is validated before any
  job changes.
  """
  @spec schedule_action(attrs(), map() | nil) :: {:ok, Job.t()} | {:error, term()}
  def schedule_action(attrs, actor) when is_map(attrs) do
    with {:ok, schedule_id} <- fetch_non_empty_string(attrs, :schedule_id),
         {:ok, action_key} <- fetch_non_empty_string(attrs, :action_key),
         {:ok, params} <- fetch_params(attrs),
         {:ok, scheduled_at} <- fetch_utc_future_datetime(attrs),
         {:ok, module, actor} <- authorize_action(action_key, actor),
         {:ok, validated_params} <- validate_action_params(module, params) do
      args = %{
        schedule_id: schedule_id,
        action_key: action_key,
        params: validated_params,
        actor: Map.replace_lazy(actor, :person, &Map.take(&1, [:id]))
      }

      store_schedule(schedule_id, args, scheduled_at, actor.user_id)
    end
  end

  def schedule_action(_attrs, _actor), do: {:error, :invalid_params}

  @doc "Resolves a target and checks current agent grants and requester identity."
  def authorize_action(action_key, actor) do
    with {:ok, module} <- resolve_action(action_key),
         {:ok, actor} <- current_actor(actor),
         :ok <- authorize_grant(action_key, actor) do
      {:ok, module, actor}
    end
  end

  defp authorize_grant(action_key, actor) do
    %{response: response} =
      Event.new(%{action_key: action_key}, :agent,
        actor: actor,
        opts: [action: :authorize_scheduled_action, confidential: true]
      )
      |> NodeRouter.dispatch()

    response
  end

  defp current_actor(actor) do
    with {:ok, %{user_id: user_id, configured_agent_id: agent_id} = actor} <-
           ExecutionActor.validate(actor),
         true <- user_id in 1..9_223_372_036_854_775_807,
         true <- agent_id in 1..9_223_372_036_854_775_807,
         {:ok, _user} <- BOActor.current_user(actor),
         {:ok, actor} <- refresh_person(actor) do
      {:ok,
       Map.take(actor, [:configured_agent_id, :user_id, :person, :kind, :subject, :provider])}
    else
      _ -> {:error, :action_not_authorized}
    end
  end

  defp refresh_person(%{person: %{id: id}} = actor) do
    case People.get_active_literal_person(id) do
      nil -> {:error, :action_not_authorized}
      person -> {:ok, %{actor | person: Map.take(person, [:id, :full_name, :team_ids])}}
    end
  end

  defp refresh_person(actor), do: {:ok, actor}

  defp resolve_action(action_key) when is_binary(action_key) do
    case Enum.find(Registry.tools(), &(&1.key == action_key)) do
      %{schedule_available: false} -> {:error, {:unknown_action, action_key}}
      %{module: module} -> {:ok, module}
      nil -> {:error, {:unknown_action, action_key}}
    end
  end

  defp resolve_action(action_key), do: {:error, {:unknown_action, action_key}}

  @doc """
  Normalizes and validates params against an action's declared input schema.

  Delegates to `Zaq.Agent.Tools.ActionContract.validate/2` without executing the action.
  """
  @spec validate_action_params(module(), map()) :: {:ok, map()} | {:error, term()}
  def validate_action_params(module, params) when is_map(params),
    do: ActionContract.validate(module, params)

  defp store_schedule(schedule_id, args, scheduled_at, owner_id) do
    Repo.transaction(fn ->
      # A row lock alone cannot serialize concurrent inserts when the schedule is new.
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
        "scheduled_action:" <> schedule_id
      ])

      result =
        case lock_pending_schedule(schedule_id) do
          nil ->
            args
            |> Worker.new(
              queue: @queue,
              scheduled_at: scheduled_at,
              meta: %{"step" => "scheduled_action"}
            )
            |> JobTracking.insert_root(owner_id, true)

          %Job{meta: %{"owner_id" => ^owner_id}} = job ->
            job
            |> Ecto.Changeset.change(args: args, scheduled_at: scheduled_at)
            |> Repo.update()

          %Job{} ->
            {:error, :schedule_not_owned}
        end

      case result do
        {:ok, job} -> job
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp lock_pending_schedule(schedule_id) do
    from(j in Job,
      where: j.worker == ^inspect(Worker) and j.queue == ^to_string(@queue),
      where: j.state == "scheduled",
      where: fragment("?->>'schedule_id' = ?", j.args, ^schedule_id),
      where: fragment("?->>'step' = 'scheduled_action'", j.meta),
      lock: "FOR UPDATE"
    )
    |> Repo.one()
  end

  defp fetch_non_empty_string(attrs, key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:invalid_field, key, :blank}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:invalid_field, key, :required_string}}
    end
  end

  defp fetch_params(attrs) do
    case Map.get(attrs, :params) || Map.get(attrs, "params") do
      params when is_map(params) -> {:ok, params}
      _ -> {:error, {:invalid_field, :params, :required_map}}
    end
  end

  defp fetch_utc_future_datetime(attrs) do
    case Map.get(attrs, :scheduled_at) || Map.get(attrs, "scheduled_at") do
      %DateTime{} = datetime -> validate_utc_future_datetime(datetime)
      _ -> {:error, {:invalid_field, :scheduled_at, :required_utc_datetime}}
    end
  end

  defp validate_utc_future_datetime(%DateTime{} = datetime) do
    cond do
      datetime.time_zone != "Etc/UTC" or datetime.utc_offset != 0 or datetime.std_offset != 0 ->
        {:error, {:invalid_field, :scheduled_at, :must_be_utc}}

      DateTime.compare(datetime, DateTime.utc_now()) != :gt ->
        {:error, {:invalid_field, :scheduled_at, :must_be_future}}

      true ->
        {:ok, datetime}
    end
  end
end
