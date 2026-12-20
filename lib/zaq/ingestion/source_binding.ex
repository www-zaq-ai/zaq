defmodule Zaq.Ingestion.SourceBinding do
  @moduledoc """
  Durable source locator for indexed content. A binding identifies the source policy
  target and exact owner route, but does not prove current existence, access or ancestry.
  Owner facts must be refreshed before policy resolution.
  """

  import Ecto.Query

  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Events.{Helper, TrustedContext}
  alias Zaq.Ingestion.{Document, ExternalSource, RecordSource}
  alias Zaq.Repo
  alias Zaq.ResourcePolicies.ResourceRef

  @enforce_keys [:resource, :provider, :config_id, :provider_record_id, :kind]
  defstruct [:resource, :provider, :config_id, :provider_record_id, :kind]

  @max_document_id 9_223_372_036_854_775_807

  @type t :: %__MODULE__{
          resource: ResourceRef.t(),
          provider: String.t(),
          config_id: String.t(),
          provider_record_id: String.t(),
          kind: :file
        }

  @doc """
  Reloads a document by ID; supplied struct fields are ignored. Missing rows return
  `:not_found`; unbound, partial or invalid persisted coordinates return
  `:unresolved_source`. A locator is never authorization to access the source.
  """
  @spec from_document(Document.t() | pos_integer()) :: {:ok, t()} | {:error, atom()}
  def from_document(%Document{id: id}), do: from_document(id)

  def from_document(id) when is_integer(id) and id > 0 and id <= @max_document_id do
    case Repo.get(Document, id) do
      nil -> {:error, :not_found}
      document -> from_persisted(document)
    end
  end

  def from_document(_), do: {:error, :unresolved_source}

  @doc "Reloads up to 1,000 distinct IDs in one query; rejects larger batches without querying."
  @spec from_documents([Document.t() | pos_integer()]) ::
          {:ok, %{pos_integer() => t()}} | {:error, atom()}
  def from_documents(documents) when is_list(documents) do
    case distinct_ids(documents) do
      {:ok, ids} -> reload_documents(ids)
      error -> error
    end
  end

  def from_documents(_), do: {:error, :unresolved_source}

  defp distinct_ids(documents) do
    Enum.reduce_while(documents, {:ok, MapSet.new()}, fn document, {:ok, ids} ->
      id =
        case document do
          %Document{id: value} -> value
          value -> value
        end

      cond do
        not valid_document_id?(id) ->
          {:halt, {:error, :unresolved_source}}

        MapSet.member?(ids, id) ->
          {:cont, {:ok, ids}}

        MapSet.size(ids) == 1000 ->
          {:halt, {:error, :source_batch_too_large}}

        true ->
          {:cont, {:ok, MapSet.put(ids, id)}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, MapSet.to_list(ids)}
      error -> error
    end
  end

  defp valid_document_id?(id) when is_integer(id) and id > 0 and id <= @max_document_id,
    do: true

  defp valid_document_id?(_id), do: false

  defp reload_documents([]), do: {:ok, %{}}

  defp reload_documents(ids) do
    rows = Repo.all(from d in Document, where: d.id in ^ids)

    if length(rows) == length(ids), do: document_bindings(rows), else: {:error, :not_found}
  end

  defp document_bindings(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, bindings} ->
      case from_persisted(row) do
        {:ok, binding} -> {:cont, {:ok, Map.put(bindings, row.id, binding)}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Projects complete signed v2 file identity; this snapshot still needs an exact current owner read."
  @spec from_record(Record.t()) :: {:ok, t()} | {:error, atom()}
  def from_record(%Record{} = record) do
    with {:ok, claims} <- Provenance.verify_source(record),
         "file" <- claims["kind"],
         {:ok, resource} <-
           resource_for(claims["provider"], claims["config_id"], claims["provider_record_id"]) do
      {:ok,
       %__MODULE__{
         resource: resource,
         provider: claims["provider"],
         config_id: claims["config_id"],
         provider_record_id: claims["provider_record_id"],
         kind: :file
       }}
    else
      {:error, :source_refresh_required} = error -> error
      _ -> {:error, :invalid_source_provenance}
    end
  end

  def from_record(_), do: {:error, :invalid_source_provenance}

  @doc "Whether the source route has a supported ancestry owner."
  def supported?(source) do
    case ExternalSource.coordinates(source) do
      {:ok, {provider, _config_id, _file_id}} -> provider in ["disk", "google_drive"]
      :error -> false
    end
  end

  @doc "Reads an exact source route through its owner and verifies the returned identity."
  @spec refresh(String.t(), map(), boolean()) :: {:ok, t(), Record.t()} | {:error, term()}
  def refresh(source, context, include_permissions \\ false) do
    with {:ok, {provider, config_id, file_id}} <- ExternalSource.coordinates(source),
         {:ok, _resource} <- resource_for(provider, config_id, file_id) do
      params = %{
        "config_id" => config_id,
        "file_id" => file_id,
        "include_permissions" => include_permissions
      }

      context = RecordSource.channels_context(context)
      opts = [confidential: true, data_source_bridge_module: context.data_source_bridge_module]

      :channels
      |> Helper.build_and_dispatch_invoke_event(
        %{provider: provider, params: params},
        :data_source_ancestry,
        TrustedContext.event_builder_opts(context, event_opts: opts)
      )
      |> Map.get(:response)
      |> verify_owner(source)
    else
      :error -> {:error, :invalid_source_reference}
      {:error, :invalid_resource} -> {:error, :source_identity_changed}
    end
  end

  defp verify_owner(
         {:ok, %{record: %Record{} = record, resource: resource, parent_revision: revision}},
         source
       ) do
    with {:ok, binding} <- from_record(record),
         {:ok, claims} <- Provenance.verify_source(record),
         true <- source == ExternalSource.source(record) || {:error, :source_identity_changed},
         true <- claims["parent_revision"] == revision || {:error, :invalid_source_provenance},
         true <- owner_resource?(binding, resource) || {:error, :invalid_source_provenance} do
      {:ok, binding, record}
    end
  end

  defp verify_owner({:error, _reason} = error, _source), do: error
  defp verify_owner(_response, _source), do: {:error, :source_refresh_failed}

  defp owner_resource?(%__MODULE__{provider: "disk", resource: ref}, resource),
    do: resource == ref

  defp owner_resource?(%__MODULE__{} = binding, resource) do
    resource == Map.take(binding, [:provider, :config_id, :provider_record_id])
  end

  @doc "Checks a locked document's saved identity and adds binding fields to its write."
  @spec put_changes(Ecto.Changeset.t(), t() | nil) :: {:ok, Ecto.Changeset.t()} | {:error, atom()}
  def put_changes(%Ecto.Changeset{data: %Document{} = document} = changeset, binding) do
    case {from_persisted(document), unbound?(document)} do
      {{:ok, ^binding}, _} ->
        {:ok, changeset}

      {{:ok, _different}, _} ->
        {:error, :source_identity_changed}

      {{:error, :unresolved_source}, true} ->
        {:ok, Ecto.Changeset.change(changeset, columns(binding))}

      {{:error, :unresolved_source}, false} ->
        {:error, :unresolved_source}
    end
  end

  @doc "Ensures permission sync addresses the saved owner route when a binding is present."
  def check_route(%Document{} = document) do
    case {from_persisted(document), unbound?(document)} do
      {{:ok, binding}, _} ->
        route = {binding.provider, binding.config_id, binding.provider_record_id}

        if ExternalSource.coordinates(document.source) == {:ok, route},
          do: :ok,
          else: {:error, :source_identity_changed}

      {{:error, :unresolved_source}, true} ->
        :ok

      {{:error, :unresolved_source}, false} ->
        {:error, :unresolved_source}
    end
  end

  defp unbound?(document),
    do: Enum.all?(columns(nil), fn {field, _value} -> is_nil(Map.fetch!(document, field)) end)

  @doc false
  @spec columns(t()) :: keyword()
  def columns(%__MODULE__{} = binding) do
    {type, id} = binding.resource

    [
      source_policy_type: type,
      source_policy_id: id,
      source_kind: "file",
      source_provider: binding.provider,
      source_config_id: binding.config_id,
      source_native_id: binding.provider_record_id
    ]
  end

  def columns(nil) do
    [
      source_policy_type: nil,
      source_policy_id: nil,
      source_kind: nil,
      source_provider: nil,
      source_config_id: nil,
      source_native_id: nil
    ]
  end

  defp from_persisted(%Document{} = document) do
    with "file" <- document.source_kind,
         {:ok, ref} <- ResourceRef.new({document.source_policy_type, document.source_policy_id}),
         {:ok, ^ref} <-
           resource_for(
             document.source_provider,
             document.source_config_id,
             document.source_native_id
           ) do
      {:ok,
       %__MODULE__{
         resource: ref,
         provider: document.source_provider,
         config_id: document.source_config_id,
         provider_record_id: document.source_native_id,
         kind: :file
       }}
    else
      _ -> {:error, :unresolved_source}
    end
  end

  defp resource_for("disk", config_id, native_id) do
    with {:ok, {"channel_config", ^config_id}} <-
           ResourceRef.new({"channel_config", config_id}),
         {:ok, ref} <- ResourceRef.new({"storage_entry", native_id}) do
      {:ok, ref}
    else
      _ -> {:error, :invalid_resource}
    end
  end

  defp resource_for(provider, config_id, native_id),
    do: ResourceRef.data_source(provider, config_id, native_id)
end
