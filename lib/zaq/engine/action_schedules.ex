defmodule Zaq.Engine.ActionSchedules do
  @moduledoc """
  Engine-owned scheduler for one-off action execution backed by Oban.

  Pending schedules can only be replaced by their owner: the requesting Back
  Office user or the service principal authorized by the catalog entry.
  """

  import Ecto.Query

  alias Jido.Action.Catalog.Entry
  alias Jido.AI.ToolAdapter
  alias Oban.Job
  alias Zaq.Accounts.BOActor
  alias Zaq.Accounts.People
  alias Zaq.Agent.Events, as: AgentEvents
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Engine.Extension.ProviderActions
  alias Zaq.Identity.ExecutionActor
  alias Zaq.NodeRouter
  alias Zaq.Oban.JobTracking
  alias Zaq.Repo
  alias Zaq.System.SecretConfig

  @queue :scheduled_actions
  @service_pending_limit 64
  @max_confidential_params_bytes 262_144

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
         {:ok, key, action, actor} <- authorize_target(action_key, actor, :registered),
         {:ok, validated_params} <- validate_action_params(action, params),
         {:ok, args} <- stored_params(action, validated_params) do
      args = Map.merge(args, %{schedule_id: schedule_id, action_key: key})
      attempts = if ToolAdapter.single_attempt?(action), do: 1, else: 3
      store_schedule(args, scheduled_at, actor, attempts)
    end
  end

  def schedule_action(_attrs, _actor), do: {:error, :invalid_params}

  @doc "Resolves a stored target and checks its current grants and requester identity."
  def authorize_action(action_key, actor) do
    with {:ok, _key, action, actor} <- authorize_target(action_key, actor, :stored) do
      {:ok, action, actor}
    end
  end

  defp authorize_target(key, actor, mode) do
    with {:ok, canonical_key, action} <- ActionContract.resolve(key, mode),
         {:ok, actor} <- ExecutionActor.validate(actor),
         {:ok, actor} <- authorize_actor(action, canonical_key, actor),
         :ok <- ProviderActions.schedule_access(canonical_key, actor) do
      {:ok, canonical_key, action, actor}
    else
      {:error, reason} when reason in [:missing_execution_actor, :invalid_execution_actor] ->
        {:error, :action_not_authorized}

      {:error, _} = error ->
        error
    end
  end

  defp authorize_actor(
         %Entry{metadata: %{schedule_owner: owner}},
         _key,
         %{kind: :system, subject: owner} = actor
       ),
       do: {:ok, actor}

  defp authorize_actor(_action, _key, %{kind: :system}), do: {:error, :action_not_authorized}

  defp authorize_actor(_action, key, actor) do
    with {:ok, actor} <- current_actor(actor),
         :ok <- authorize_grant(key, actor) do
      {:ok, actor}
    end
  end

  defp authorize_grant(action_key, actor) do
    # Older Agent nodes recognize the scheduled Action event during rolling upgrades.
    action_key
    |> AgentEvents.registered_action_grant(actor, action: :authorize_scheduled_action)
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp current_actor(actor) do
    with %{user_id: user_id, configured_agent_id: agent_id} <- actor,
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

  @doc """
  Normalizes and validates params against an action's declared input schema.

  Delegates to `Zaq.Agent.Tools.ActionContract.validate/2` without executing the action.
  """
  @spec validate_action_params(ToolAdapter.tool(), map()) :: {:ok, map()} | {:error, term()}
  def validate_action_params(action, params) when is_map(params),
    do: ActionContract.validate(action, params)

  defp stored_params(action, params) do
    if ActionContract.confidential?(action) do
      with {:ok, json} <- Jason.encode(params, maps: :strict),
           true <- byte_size(json) <= @max_confidential_params_bytes,
           {:ok, encrypted} <- SecretConfig.encrypt(json) do
        {:ok, %{encrypted_params: encrypted}}
      else
        _ -> {:error, :confidential_action_params_unavailable}
      end
    else
      {:ok, %{params: params}}
    end
  end

  defp store_schedule(args, scheduled_at, actor, attempts) do
    {user_id, service_owner, args} = job_owner(actor, args)

    Repo.transaction(fn ->
      # The owner lock also serializes quota checks for new service jobs.
      lock_schedule(service_owner, args.schedule_id)
      pending = pending_schedules(service_owner)
      job = lock_pending_schedule(pending, args.schedule_id)

      case upsert_schedule(job, args, scheduled_at, {user_id, service_owner, pending}, attempts) do
        {:ok, job} -> job
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Claims a due provider job atomically without holding the schedule lock during dispatch."
  def claim_provider_job(
        %Job{meta: %{"provider_owner" => owner}, args: %{"schedule_id" => schedule_id}} = job
      )
      when is_integer(job.id) and is_binary(owner) and is_binary(schedule_id) do
    case Repo.transact(fn ->
           lock_schedule(owner, schedule_id)
           claim_provider_job_locked(owner, schedule_id, job)
         end) do
      {:ok, _} -> :ok
      {:error, {:not_due, seconds}} -> {:snooze, seconds}
      {:error, reason} -> {:cancel, {:error, reason}}
    end
  end

  def claim_provider_job(%Job{meta: %{"provider_owner" => _}}),
    do: {:cancel, {:error, :provider_schedule_superseded}}

  def claim_provider_job(%Job{}), do: :ok

  defp lock_schedule(owner, schedule_id) do
    key =
      if owner,
        do: "service_scheduled_actions:" <> owner,
        else: "scheduled_action:" <> schedule_id

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [key])
  end

  defp claim_provider_job_locked(owner, schedule_id, job) do
    schedules = owner_schedules(owner)

    with %Job{state: state, args: args, scheduled_at: due, meta: meta} = current
         when state in ["scheduled", "available", "executing"] and args == job.args <-
           Repo.one(from j in schedules, where: j.id == ^job.id, lock: "FOR UPDATE"),
         false <-
           Repo.exists?(
             from j in schedules,
               where: j.id > ^job.id and fragment("?->>'schedule_id' = ?", j.args, ^schedule_id)
           ) do
      claim_due_provider_job(current, due, meta)
    else
      _ -> {:error, :provider_schedule_superseded}
    end
  end

  defp claim_due_provider_job(job, due, meta) do
    remaining = DateTime.diff(due, DateTime.utc_now(), :microsecond)

    cond do
      meta["provider_dispatch_claimed"] == true ->
        {:error, :provider_schedule_already_claimed}

      remaining > 0 ->
        {:error, {:not_due, div(remaining + 999_999, 1_000_000)}}

      true ->
        job
        |> Ecto.Changeset.change(meta: Map.put(meta, "provider_dispatch_claimed", true))
        |> Repo.update()
    end
  end

  defp job_owner(%{kind: :system, subject: owner}, args), do: {nil, owner, args}

  defp job_owner(%{user_id: user_id} = actor, args) do
    {user_id, nil, Map.put(args, :actor, Map.replace_lazy(actor, :person, &Map.take(&1, [:id])))}
  end

  defp upsert_schedule(nil, args, due, {user_id, service_owner, pending}, attempts) do
    if service_owner && Repo.aggregate(pending, :count) >= @service_pending_limit do
      {:error, :schedule_limit}
    else
      meta = %{"step" => "scheduled_action"}
      meta = if service_owner, do: Map.put(meta, "provider_owner", service_owner), else: meta

      args
      |> Worker.new(queue: @queue, scheduled_at: due, meta: meta, max_attempts: attempts)
      |> JobTracking.insert_root(user_id, true)
    end
  end

  defp upsert_schedule(
         %Job{meta: %{"owner_id" => user_id}} = job,
         args,
         due,
         {user_id, _service_owner, _pending},
         attempts
       ) do
    job
    |> Ecto.Changeset.change(args: args, scheduled_at: due, max_attempts: attempts)
    |> Repo.update()
  end

  defp upsert_schedule(%Job{}, _args, _due, _owner, _attempts),
    do: {:error, :schedule_not_owned}

  defp pending_schedules(service_owner) do
    from(j in owner_schedules(service_owner),
      where: j.state == "scheduled",
      where: fragment("COALESCE(?->>'provider_dispatch_claimed', 'false') = 'false'", j.meta)
    )
  end

  defp owner_schedules(service_owner) do
    from(j in Job,
      where: j.worker == ^inspect(Worker) and j.queue == ^to_string(@queue),
      where: fragment("COALESCE(?->>'provider_owner', '') = ?", j.meta, ^(service_owner || "")),
      where: fragment("?->>'step' = 'scheduled_action'", j.meta)
    )
  end

  defp lock_pending_schedule(pending, schedule_id) do
    from(j in pending,
      where: fragment("?->>'schedule_id' = ?", j.args, ^schedule_id),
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
