defmodule ZaqWeb.Live.BO.Communication.ChannelConfigPersistence do
  @moduledoc false

  import Ecto.Query

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Repo

  @spec persist(:new | :edit, ChannelConfig.t() | nil, map(), String.t(), (Ecto.Changeset.t(),
                                                                           String.t() ->
                                                                             Ecto.Changeset.t())) ::
          {:ok, ChannelConfig.t()} | {:error, Ecto.Changeset.t()}
  def persist(modal, existing_config, params, provider, validate_fun)
      when modal in [:new, :edit] and is_map(params) and is_function(validate_fun, 2) do
    base = if modal == :new, do: %ChannelConfig{}, else: existing_config

    changeset =
      base
      |> ChannelConfig.changeset(params)
      |> validate_fun.(provider)

    persist(modal, changeset)
  end

  defp persist(:new, changeset), do: Repo.insert(changeset)
  defp persist(:edit, changeset), do: Repo.update(changeset)

  def save_linked_device(
        %{provider: provider, attempt_id: attempt, credential_id: id} = request,
        user_id
      )
      when is_integer(id) and id > 0 do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["pairing:#{attempt}"])

      config =
        Repo.one(
          from c in ChannelConfig,
            where: c.provider == ^provider and c.settings["pairing_attempt_id"] == ^attempt,
            lock: "FOR UPDATE"
        )

      save_pairing(config, request, user_id)
    end)
  end

  def save_linked_device(_, _), do: {:error, :unauthorized}

  defp save_pairing(
         nil,
         %{op: :persist, account_id: id, name: name, settings: settings} = request,
         user_id
       )
       when is_binary(id) and id != "" and is_map(settings) do
    settings =
      Map.merge(settings, %{
        "account_id" => id,
        "paired_by" => user_id,
        "pairing_attempt_id" => request.attempt_id,
        "files_pending" => true,
        "connect" => %{"credential_id" => to_string(request.credential_id)}
      })

    attrs = %{name: name, provider: request.provider, kind: "retrieval", settings: settings}
    persist(:new, ChannelConfig.changeset(%ChannelConfig{}, attrs))
  end

  defp save_pairing(
         %ChannelConfig{
           enabled: true,
           archived_at: nil,
           kind: "retrieval",
           settings: %{"paired_by" => user_id, "account_id" => account} = settings
         } = config,
         request,
         user_id
       ) do
    binding = to_string(request.credential_id)

    case {settings["connect"]["credential_id"], request} do
      {^binding, %{op: :persist, account_id: ^account}} ->
        {:ok, config}

      {^binding, %{op: :start, id: id}} when id == config.id ->
        persist(
          :edit,
          Ecto.Changeset.change(config, settings: Map.delete(settings, "files_pending"))
        )

      _ ->
        {:error, :unauthorized}
    end
  end

  defp save_pairing(_, _, _), do: {:error, :unauthorized}
end
