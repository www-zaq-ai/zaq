defmodule Zaq.Engine.Extension.HttpCredentials.Contract do
  @moduledoc "Defines the gateway management scope and the secret-free Action wire contract."

  alias Zaq.System, as: Settings
  alias Zaq.System.HttpCredentialProviderRef

  @page_size 50
  @access_scope "extension"
  @provider_attributes [auth_kind: "custom", placement: "authorization"]

  def object(fields), do: Zoi.object(fields, unrecognized_keys: :error)

  def id, do: Zoi.integer() |> Zoi.min(1) |> Zoi.max(9_223_372_036_854_775_807)
  def name, do: Zoi.string() |> Zoi.min(2) |> Zoi.max(255)
  def scheme, do: Zoi.string() |> Zoi.min(1) |> Zoi.max(64)
  def hosts, do: Zoi.list(Zoi.string() |> Zoi.min(1) |> Zoi.max(254)) |> Zoi.min(1) |> Zoi.max(32)
  def token, do: Zoi.string() |> Zoi.max(8192) |> Zoi.regex(~r/\A[!-~]+\z/)

  def provider do
    object(%{
      id: id(),
      name: name(),
      authorization_scheme: scheme(),
      host_patterns: hosts(),
      enabled: Zoi.boolean()
    })
  end

  def credential, do: object(%{id: id(), name: name(), provider_id: id()})

  def page(item) do
    object(%{items: Zoi.list(item), next_after_id: id() |> Zoi.optional()})
  end

  def outcome(%Zoi.Types.Map{fields: fields}, errors) do
    fields
    |> Map.new(fn {key, schema} -> {key, Zoi.optional(schema)} end)
    |> Map.put(:error, Zoi.enum(errors) |> Zoi.optional())
    |> object()
  end

  def deletion(errors) do
    outcome(object(%{deleted: Zoi.boolean()}), [:not_found, :persistence_failed | errors])
  end

  def execution_access, do: [access_scopes: ["shared", @access_scope]]

  def provider_options, do: [filters: provider_filters(), access_scope: @access_scope]

  def provider_attributes(params) do
    params
    |> Map.take([:name, :authorization_scheme, :host_patterns, :enabled])
    |> Map.merge(Map.new(@provider_attributes))
  end

  def credential_options(provider_id) do
    with {:ok, provider_ref} <- HttpCredentialProviderRef.format(provider_id),
         provider when not is_nil(provider) <-
           Settings.get_http_credential_provider(provider_id, provider_options()) do
      {:ok, provider_ref,
       [
         filters: [
           access_scope: @access_scope,
           provider: provider_ref,
           auth_kind: "api_key",
           secret_binding: :configuration
         ],
         provider_filters: provider_filters(),
         access_scope: @access_scope,
         plaintext_secrets: true
       ]}
    else
      _ -> {:error, :not_found}
    end
  end

  defp provider_filters, do: [access_scope: @access_scope] ++ @provider_attributes

  def list_options(opts, params) do
    opts ++ [limit: @page_size + 1] ++ Keyword.new(Map.take(params, [:id, :after_id]))
  end

  def page_result(records, project) do
    {items, remaining} = Enum.split(records, @page_size)
    result = %{items: Enum.map(items, project)}

    {:ok,
     if(remaining == [], do: result, else: Map.put(result, :next_after_id, List.last(items).id))}
  end

  def provider_info(provider),
    do: Map.take(provider, [:id, :name, :authorization_scheme, :host_patterns, :enabled])

  def credential_info(credential, provider_id),
    do: %{id: credential.id, name: credential.name, provider_id: provider_id}

  def result({:ok, record}, project), do: {:ok, project.(record)}

  def result({:error, %Ecto.Changeset{} = changeset}, _project) do
    reason =
      cond do
        changeset.errors[:id] -> :not_found
        encryption_error?(changeset) -> :encryption_failed
        unique_name_error?(changeset) -> :name_taken
        true -> :invalid_configuration
      end

    {:ok, %{error: reason}}
  end

  def result({:error, reason}, _project)
      when reason in [:not_found, :provider_in_use, :encryption_failed],
      do: {:ok, %{error: reason}}

  def result({:error, _reason}, _project), do: {:ok, %{error: :persistence_failed}}

  defp unique_name_error?(changeset) do
    case changeset.errors[:name] do
      {_message, options} -> options[:constraint] == :unique
      nil -> false
    end
  end

  defp encryption_error?(changeset) do
    case changeset.errors[:api_key] do
      {_message, options} -> options[:validation] == :encryption
      nil -> false
    end
  end
end
