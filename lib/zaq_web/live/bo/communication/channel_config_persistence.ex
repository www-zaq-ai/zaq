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

  def save_linked_device(%{provider: provider, attempt_id: attempt} = request, user_id) do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["pairing:#{attempt}"])

      config =
        Repo.one(
          from c in ChannelConfig,
            where: c.provider == ^provider and c.settings["pairing_attempt_id"] == ^attempt,
            lock: "FOR UPDATE"
        )

      case save_pairing(config, request, user_id) do
        {:ok, config} -> {:ok, config}
        _ -> {:error, :save_failed}
      end
    end)
  end

  defp save_pairing(
         nil,
         %{
           op: :persist,
           provider: provider,
           attempt_id: attempt,
           account: %{external_id: id} = account
         },
         user_id
       )
       when is_binary(id) and id != "" do
    persist(:new, ChannelConfig.linked_device_changeset(provider, attempt, user_id, account))
  end

  defp save_pairing(
         %ChannelConfig{
           enabled: true,
           archived_at: nil,
           kind: "retrieval",
           settings: %{"paired_by" => user_id, "account_id" => account} = settings,
           id: id
         } = config,
         request,
         user_id
       ) do
    case request do
      %{op: :persist, account: %{external_id: ^account}} ->
        {:ok, config}

      %{op: :start, id: ^id} ->
        persist(
          :edit,
          ChannelConfig.changeset(config, %{settings: Map.delete(settings, "files_pending")})
        )

      _ ->
        {:error, :unauthorized}
    end
  end

  defp save_pairing(_, _, _), do: {:error, :unauthorized}
end
