defmodule Zaq.Engine.Extension.HttpCredentials do
  @moduledoc """
  Scopes HTTP provider and credential management to records created by the authenticated
  gateway for this ZAQ database. System and Connect own the underlying mutations.
  """

  import Ecto.Query
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Repo
  alias Zaq.System, as: Settings
  alias Zaq.System.{HttpCredentialProvider, HttpCredentialProviderRef, SecretConfig}

  @page_size 50

  @doc "Lists or looks up gateway-managed providers without exposing arbitrary metadata."
  def list_providers(params) do
    HttpCredentialProvider
    |> where([provider], provider.gateway_managed)
    |> select(
      [provider],
      map(provider, [:id, :name, :authorization_scheme, :host_patterns, :enabled])
    )
    |> page(params)
  end

  @doc "Creates a scoped provider or updates the selected scoped provider."
  def save_provider(params) do
    attrs =
      params
      |> Map.take([:name, :authorization_scheme, :host_patterns, :enabled])
      |> Map.merge(%{auth_kind: "custom", placement: "authorization"})

    case params do
      %{id: id} ->
        transaction(fn -> update_provider(id, attrs) end)

      _ ->
        Settings.create_http_credential_provider(attrs, gateway_managed: true)
    end
    |> result(&provider_info/1)
  end

  @doc "Removes a scoped provider if no credential references it."
  def delete_provider(id) do
    transaction(fn -> remove_provider(id) end)
    |> result(fn _ -> %{deleted: true} end)
  end

  defp update_provider(id, attrs) do
    with {:ok, provider} <- lock_provider(id),
         do: Settings.update_http_credential_provider(provider, attrs)
  end

  defp remove_provider(id) do
    with {:ok, provider} <- lock_provider(id),
         {:ok, deleted} <- Settings.delete_http_credential_provider(provider) do
      {:ok, deleted}
    else
      {:error, %Ecto.Changeset{errors: [id: _]}} -> {:error, :provider_in_use}
      error -> error
    end
  end

  @doc "Lists or looks up secret-free credential metadata for a scoped provider."
  def list_credentials(%{provider_id: provider_id} = params) do
    with {:ok, _provider} <- scoped_provider(provider_id),
         {:ok, provider_ref} <- HttpCredentialProviderRef.format(provider_id) do
      provider_ref
      |> credentials()
      |> select([credential], %{
        id: credential.id,
        name: credential.name,
        provider_id: type(^provider_id, credential.id)
      })
      |> page(params)
    else
      {:error, reason} -> {:ok, %{error: reason}}
    end
  end

  @doc "Creates or replaces a credential through the existing encrypted Connect configuration."
  def save_credential(%{provider_id: provider_id} = params) do
    transaction(fn -> persist_credential(params) end)
    |> result(&credential_info(&1, provider_id))
  end

  defp persist_credential(%{provider_id: provider_id, name: name, token: token} = params) do
    with {:ok, _provider} <- lock_provider(provider_id),
         {:ok, provider_ref} <- HttpCredentialProviderRef.format(provider_id),
         {:ok, ciphertext} <- encrypt_token(token) do
      save_configuration(Map.get(params, :id), provider_ref, %{name: name, api_key: ciphertext})
    end
  end

  defp save_configuration(nil, provider_ref, attrs) do
    attrs
    |> Map.merge(%{provider: provider_ref, auth_kind: "api_key", request_format: "raw"})
    |> Connect.create_credential(gateway_managed: true)
  end

  defp save_configuration(id, provider_ref, attrs) do
    with {:ok, credential} <- lock_credential(provider_ref, id),
         do: Connect.update_credential(credential, attrs)
  end

  @doc "Deletes the selected scoped credential so its reference can no longer be resolved."
  def delete_credential(provider_id, id) do
    transaction(fn ->
      with {:ok, _provider} <- lock_provider(provider_id),
           {:ok, provider_ref} <- HttpCredentialProviderRef.format(provider_id),
           {:ok, credential} <- lock_credential(provider_ref, id) do
        Connect.delete_credential(credential)
      end
    end)
    |> result(fn _ -> %{deleted: true} end)
  end

  defp page(query, %{id: id}) do
    query
    |> where([row], row.id == ^id)
    |> Repo.all()
    |> then(&{:ok, %{items: &1}})
  end

  defp page(query, params) do
    cursor = Map.get(params, :after_id, 0)

    records =
      query
      |> where([row], row.id > ^cursor)
      |> order_by([row], asc: row.id)
      |> limit(^(@page_size + 1))
      |> Repo.all()

    {items, remaining} = Enum.split(records, @page_size)
    result = %{items: items}

    {:ok,
     if(remaining == [], do: result, else: Map.put(result, :next_after_id, List.last(items).id))}
  end

  defp scoped_provider(id) do
    case Settings.get_http_credential_provider(id) do
      %HttpCredentialProvider{gateway_managed: true} = provider -> {:ok, provider}
      _ -> {:error, :not_found}
    end
  end

  defp lock_provider(id) do
    HttpCredentialProvider
    |> where([provider], provider.id == ^id and provider.gateway_managed)
    |> lock_one()
  end

  defp credentials(provider_ref) do
    from credential in Credential,
      where:
        credential.gateway_managed and credential.auth_kind == "api_key" and
          credential.secret_binding == :configuration and credential.provider == ^provider_ref
  end

  defp lock_credential(provider_ref, id) do
    provider_ref
    |> credentials()
    |> where([credential], credential.id == ^id)
    |> lock_one()
  end

  defp lock_one(query) do
    case Repo.one(lock(query, "FOR UPDATE"), log: false, telemetry_event: nil) do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  defp transaction(operation) do
    Repo.transaction(fn ->
      case operation.() do
        {:ok, record} -> record
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp provider_info(provider),
    do: Map.take(provider, [:id, :name, :authorization_scheme, :host_patterns, :enabled])

  defp credential_info(credential, provider_id),
    do: %{id: credential.id, name: credential.name, provider_id: provider_id}

  defp encrypt_token(token) do
    case SecretConfig.encrypt(token) do
      {:ok, ciphertext} -> {:ok, ciphertext}
      {:error, _} -> {:error, :encryption_failed}
    end
  end

  defp result({:ok, record}, project), do: {:ok, project.(record)}

  defp result({:error, %Ecto.Changeset{} = changeset}, _project) do
    reason =
      case changeset.errors[:name] do
        {_message, options} ->
          if options[:constraint] == :unique, do: :name_taken, else: :invalid_configuration

        nil ->
          :invalid_configuration
      end

    {:ok, %{error: reason}}
  end

  defp result({:error, reason}, _project)
       when reason in [:not_found, :provider_in_use, :encryption_failed],
       do: {:ok, %{error: reason}}

  defp result({:error, _reason}, _project), do: {:ok, %{error: :persistence_failed}}
end
