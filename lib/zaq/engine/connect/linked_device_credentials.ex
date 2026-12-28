defmodule Zaq.Engine.Connect.LinkedDeviceCredentials do
  @moduledoc """
  Stores one opaque credential record for a confirmed linked-device connector.

  Only Engine confirmation and startup issue bindings. A listener must present
  the same binding and still belong to the enabled connector on every operation.
  """

  import Ecto.Query

  alias Zaq.Channels.Bridge
  alias Zaq.Engine.{ChannelConfig, Connect}
  alias Zaq.Repo
  alias Zaq.System.SecretConfig
  alias Zaq.Types.EncryptedString

  defmodule Binding do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:connector_id, :provider, :attempt_id, :credential_id, :profile]
    defstruct @enforce_keys
  end

  @scope "linked_device"
  @filters [
    auth_kind: "api_key",
    access_scope: @scope,
    secret_binding: :configuration,
    personal_credential_policy: :disabled,
    user_level: false
  ]
  @private [log: false, telemetry_event: nil]

  @doc "Commits a pairing once and permits activation after the adapter writes the files."
  def confirm(
        %{
          op: :persist,
          attempt_id: attempt,
          account: %{external_id: account} = identity,
          credentials: records
        },
        provider,
        attempt,
        user_id
      )
      when is_binary(account) and account != "" and is_map(records) do
    Repo.transaction(fn ->
      config =
        Repo.one(
          from(c in ChannelConfig,
            where: c.provider == ^provider and c.settings["pairing_attempt_id"] == ^attempt
          ),
          @private
        )

      case config do
        nil ->
          create_connector(provider, attempt, user_id, identity, records)

        %{settings: %{"account_id" => ^account, "paired_by" => ^user_id}} ->
          saved_receipt(config, attempt)

        _ ->
          Repo.rollback(:unauthorized)
      end
    end)
  end

  def confirm(
        %{
          op: :start,
          binding: %Binding{connector_id: id, attempt_id: attempt, provider: provider} = binding,
          runtime: id
        },
        provider,
        attempt,
        user_id
      ) do
    Repo.transaction(fn ->
      config =
        Repo.one(from(c in ChannelConfig, where: c.id == ^id, lock: "FOR UPDATE"), @private)

      with %{settings: %{"paired_by" => ^user_id, "pairing_attempt_id" => ^attempt} = settings} <-
             config,
           {^binding, _, _} <- load!(id, provider, :confirm) do
        config
        |> Ecto.Changeset.change(settings: Map.delete(settings, "files_pending"))
        |> Repo.update!(@private)
      else
        _ -> Repo.rollback(:unauthorized)
      end
    end)
  end

  def confirm(_, _, _, _), do: {:error, :invalid_request}

  defp create_connector(provider, attempt, user_id, identity, records) do
    changeset = ChannelConfig.linked_device_changeset(provider, attempt, user_id, identity)

    with {:ok, saved} <- Repo.insert(changeset, @private),
         {:ok, binding} <- provision(saved, records, attempt) do
      receipt(saved, binding)
    else
      _ -> Repo.rollback(:save_failed)
    end
  end

  defp saved_receipt(config, attempt) do
    case load!(config.id, config.provider, :confirm) do
      {%Binding{attempt_id: ^attempt} = binding, _, _} -> receipt(config, binding)
      _ -> Repo.rollback(:save_failed)
    end
  end

  defp receipt(config, binding) do
    %{receipt: Map.take(config, [:id, :name]), binding: binding, runtime: config.id}
  end

  @doc "Creates the private credential inside the authorized connector confirmation transaction."
  def provision(%ChannelConfig{id: id, provider: provider}, records, attempt_id)
      when is_integer(id) and is_binary(provider) and is_map(records) and map_size(records) == 1 do
    with [{{namespace, key}, value}] <- Map.to_list(records),
         true <- Enum.all?([attempt_id, namespace, key, value], &(is_binary(&1) and &1 != "")) do
      transaction(fn ->
        {true, settings} = active_settings!(id, provider)

        metadata = %{
          "connector_id" => id,
          "account_id" => settings["account_id"],
          "attempt_id" => attempt_id,
          "namespace" => namespace,
          "key" => key
        }

        create(id, provider, settings, metadata, value)
      end)
    else
      _ -> {:error, :invalid_credentials}
    end
  end

  def provision(_, _, _), do: {:error, :invalid_credentials}

  @doc "Restores the stable profile for Engine-owned saved connector startup."
  def binding_for(%{id: id, provider: provider})
      when is_integer(id) and is_binary(provider) do
    transaction(fn ->
      {binding, _, _} = load!(id, provider, :restore)
      {:ok, binding}
    end)
  end

  def binding_for(_), do: {:error, :unauthorized}

  @doc "Blocks protocol writes and startup while the selected profile is being removed."
  def prepare_cleanup(%ChannelConfig{id: id, provider: provider}) do
    transaction(fn ->
      {binding, metadata, _} = load!(id, provider, :cleanup)

      unless metadata["deleting"] do
        :ok = replace(binding, metadata, %{metadata: Map.put(metadata, "deleting", true)})
      end

      {:ok, binding}
    end)
  end

  @doc "Removes the cleared credential in the connector archive transaction."
  def delete_cleared!(%ChannelConfig{id: id, provider: provider}) do
    {binding, metadata, value} = load!(id, provider, :cleanup)

    unless metadata["deleting"] == true and metadata["cleared"] == true and is_nil(value),
      do: Repo.rollback(:cleanup_incomplete)

    case Connect.delete_credential(binding.credential_id,
           filters: [provider: provider, metadata: metadata] ++ @filters
         ) do
      {:ok, _} -> :ok
      _ -> Repo.rollback(:cleanup_incomplete)
    end
  end

  @doc false
  def execute(id, %Binding{connector_id: id, provider: provider} = expected, %{op: op} = request)
      when is_integer(id) and id > 0 and is_binary(provider) do
    transaction(fn ->
      case load!(id, provider, op) do
        {^expected, metadata, value} -> operate(request, expected, metadata, value)
        _ -> Repo.rollback(:unauthorized)
      end
    end)
  end

  def execute(_, _, _), do: {:error, :unauthorized}

  defp create(id, provider, settings, metadata, value) do
    profile = Ecto.UUID.generate()

    with {:ok, encrypted} <- EncryptedString.encrypt(profile),
         attrs = %{
           name: name(provider, id, settings),
           provider: provider,
           auth_kind: "api_key",
           request_format: "raw",
           api_key: value,
           metadata: Map.put(metadata, "profile", encrypted)
         },
         {:ok, credential} <-
           Connect.create_credential(attrs, access_scope: @scope, plaintext_secrets: true) do
      {:ok, binding(id, provider, credential.id, metadata["attempt_id"], profile)}
    else
      {:error, _} -> Repo.rollback(:storage_unavailable)
    end
  end

  defp transaction(fun) do
    case Repo.transaction(fun) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp active_settings!(id, provider, op \\ :provision) do
    unless Bridge.linked_device?(provider),
      do: Repo.rollback(:unauthorized)

    query =
      from c in ChannelConfig,
        where: c.id == ^id and c.provider == ^provider and c.kind == "retrieval",
        where: is_nil(c.archived_at),
        select: {c.enabled, c.settings},
        lock: "FOR SHARE"

    case Repo.one(query, @private) do
      {enabled, %{"account_id" => account} = settings}
      when is_binary(account) and account != "" ->
        unless enabled or op in [:cleanup, :clear], do: Repo.rollback(:unauthorized)
        {enabled, settings}

      _ ->
        Repo.rollback(:unauthorized)
    end
  end

  defp load!(id, provider, op) do
    {enabled, settings} = active_settings!(id, provider, op)

    if settings["files_pending"] == true and op not in [:confirm, :cleanup, :clear],
      do: Repo.rollback(:files_pending)

    filters = [provider: provider, name: name(provider, id, settings)] ++ @filters

    case Connect.fetch_api_key(@scope, filters) do
      {:ok, credential_id,
       %{
         "connector_id" => ^id,
         "account_id" => account,
         "profile" => profile,
         "attempt_id" => attempt,
         "namespace" => _,
         "key" => _
       } = metadata, value} ->
        if not enabled and op == :clear and metadata["deleting"] != true,
          do: Repo.rollback(:unauthorized)

        verify_access!(metadata, settings, account, op)
        binding = binding(id, provider, credential_id, attempt, decrypt!(profile))
        {binding, metadata, value}

      {:error, :unreadable_secret} ->
        Repo.rollback(:storage_unavailable)

      _ ->
        Repo.rollback(:unauthorized)
    end
  end

  defp verify_access!(metadata, settings, account, op) do
    if settings["account_id"] != account, do: Repo.rollback(:unauthorized)

    if (metadata["cleared"] || metadata["deleting"]) && op not in [:clear, :cleanup],
      do: Repo.rollback(:unauthorized)
  end

  defp decrypt!(ciphertext) when is_binary(ciphertext) do
    case SecretConfig.decrypt_strict(ciphertext) do
      {:ok, value} when value != "" -> value
      _ -> Repo.rollback(:storage_unavailable)
    end
  end

  defp decrypt!(_), do: Repo.rollback(:storage_unavailable)

  # The existing unique name constraint fences concurrent retries of the same pairing.
  defp name(provider, id, settings),
    do: "linked_device:#{provider}:#{settings["pairing_attempt_id"] || id}"

  defp binding(id, provider, credential_id, attempt, profile) do
    %Binding{
      connector_id: id,
      provider: provider,
      credential_id: credential_id,
      attempt_id: attempt,
      profile: profile
    }
  end

  defp operate(
         %{op: :get, namespace: ns, key: key},
         _,
         %{"namespace" => ns, "key" => key},
         value
       ),
       do: if(is_nil(value), do: :error, else: {:ok, value})

  defp operate(%{op: :list_keys, namespace: ns}, _, %{"namespace" => ns, "key" => key}, value),
    do: {:ok, if(is_nil(value), do: [], else: [key])}

  defp operate(
         %{op: :put, namespace: ns, key: key, value: value},
         binding,
         %{"namespace" => ns, "key" => key} = metadata,
         _
       )
       when is_binary(value) and value != "",
       do: replace(binding, metadata, %{api_key: value})

  defp operate(
         %{op: :delete, namespace: ns, key: key},
         binding,
         %{"namespace" => ns, "key" => key} = metadata,
         _
       ),
       do: replace(binding, metadata, %{api_key: nil})

  defp operate(%{op: :clear}, _, %{"cleared" => true}, _), do: :ok

  defp operate(%{op: :clear}, binding, metadata, _),
    do: replace(binding, metadata, %{api_key: nil, metadata: Map.put(metadata, "cleared", true)})

  defp operate(_, _, _, _), do: {:error, :invalid_storage_request}

  defp replace(binding, metadata, attrs) do
    # Recheck the binding under Connect's update lock so logout fences pending writes.
    case Connect.update_credential(binding.credential_id, attrs,
           filters: [provider: binding.provider, metadata: metadata] ++ @filters,
           plaintext_secrets: true
         ) do
      {:ok, _} -> :ok
      {:error, _} -> Repo.rollback(:storage_unavailable)
    end
  end
end
