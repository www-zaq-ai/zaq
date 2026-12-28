defmodule Zaq.Engine.ActionSchedules do
  @moduledoc """
  Engine-owned scheduler for one-off action execution backed by Oban.

  A pending schedule can only be replaced by its owner. User schedules are
  tracked under the requesting Back Office user. Catalog entries can also
  authorize a service principal to schedule them directly.
  """

  import Ecto.Query

  alias Jido.Action.Catalog.Entry
  alias Jido.AI.ToolAdapter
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
         {:ok, key, action, actor} <- authorized_target(action_key, actor),
         {:ok, validated_params} <- validate_action_params(action, params),
         {:ok, stored_params} <- stored_params(action, validated_params) do
      args = Map.merge(stored_params, %{schedule_id: schedule_id, action_key: key})
      attempts = if ActionContract.single_attempt?(action), do: 1, else: 3

      store_schedule(args, scheduled_at, actor, attempts)
    end
  end

  def schedule_action(_attrs, _actor), do: {:error, :invalid_params}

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

  @doc "Resolves a target and checks current agent grants and requester identity."
  def authorize_action(action_key, actor) do
    with {:ok, _key, action, actor} <- authorized_target(action_key, actor) do
      {:ok, action, actor}
    end
  end

  defp authorized_target(action_key, actor) do
    with {:ok, key, action} <- Registry.resolve_action(action_key),
         {:ok, actor} <- authorize_owner(key, action, actor) do
      {:ok, key, action, actor}
    end
  end

  defp authorize_owner(key, action, actor) do
    case ExecutionActor.validate(actor) do
      {:ok, actor} -> check_owner(key, action, actor)
      {:error, _} -> {:error, :action_not_authorized}
    end
  end

  defp check_owner(
         key,
         %Entry{id: key, metadata: %{schedule_owner: owner}},
         %{kind: :system, subject: owner} = actor
       ),
       do: {:ok, actor}

  defp check_owner(key, _action, actor) do
    with {:ok, actor} <- current_actor(actor),
         :ok <- authorize_grant(key, actor) do
      {:ok, actor}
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

  defp store_schedule(args, scheduled_at, actor, attempts) do
    {owner_id, service_owner, args} = job_owner(actor, args)

    Repo.transaction(fn ->
      # A row lock alone cannot serialize concurrent inserts when the schedule is new.
      lock_key =
        if service_owner,
          do: "service_scheduled_actions:" <> service_owner,
          else: "scheduled_action:" <> args.schedule_id

      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_key])
      pending = lock_pending_schedule(args.schedule_id, service_owner)

      case upsert_schedule(pending, args, scheduled_at, {owner_id, service_owner}, attempts) do
        {:ok, job} -> job
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp job_owner(%{kind: :system, subject: owner}, args), do: {nil, owner, args}

  defp job_owner(%{user_id: owner_id} = actor, args) do
    {owner_id, nil, Map.put(args, :actor, Map.replace_lazy(actor, :person, &Map.take(&1, [:id])))}
  end

  defp upsert_schedule(nil, args, scheduled_at, {owner_id, service_owner}, attempts) do
    with :ok <- service_capacity(service_owner) do
      meta = %{"step" => "scheduled_action"}
      meta = if service_owner, do: Map.put(meta, "provider_owner", service_owner), else: meta

      args
      |> Worker.new(
        queue: @queue,
        scheduled_at: scheduled_at,
        meta: meta,
        max_attempts: attempts
      )
      |> JobTracking.insert_root(owner_id, true)
    end
  end

  defp upsert_schedule(
         %Job{meta: %{"owner_id" => owner_id}} = job,
         args,
         scheduled_at,
         {owner_id, _service_owner},
         attempts
       ) do
    job
    |> Ecto.Changeset.change(args: args, scheduled_at: scheduled_at, max_attempts: attempts)
    |> Repo.update()
  end

  defp upsert_schedule(%Job{}, _args, _scheduled_at, _owner, _attempts),
    do: {:error, :schedule_not_owned}

  defp service_capacity(nil), do: :ok

  defp service_capacity(owner) do
    if Repo.aggregate(pending_schedules(owner), :count) < @service_pending_limit,
      do: :ok,
      else: {:error, :schedule_limit}
  end

  defp pending_schedules(provider_owner) do
    from(j in Job,
      where:
        j.worker == ^inspect(Worker) and j.queue == ^to_string(@queue) and
          j.state == "scheduled",
      where: fragment("COALESCE(?->>'provider_owner', '') = ?", j.meta, ^(provider_owner || "")),
      where: fragment("?->>'step' = 'scheduled_action'", j.meta)
    )
  end

  defp lock_pending_schedule(schedule_id, provider_owner) do
    from(j in pending_schedules(provider_owner),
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
