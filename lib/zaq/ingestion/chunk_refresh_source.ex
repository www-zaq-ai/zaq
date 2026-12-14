defmodule Zaq.Ingestion.ChunkRefreshSource do
  @moduledoc """
  Verifies the source identity and ancestry for an index refresh.
  The Ingestion role resolves authenticated user and watch authority. A signed
  Record establishes source identity separately from that authority.
  """

  alias Zaq.Accounts.{BOActor, User}
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Ingestion
  alias Zaq.Ingestion.ExternalSource

  @watch_owner_id 0

  @type identity :: %{
          source: String.t(),
          record: Record.t()
        }

  @doc "Returns the currently authorized Back Office super admin."
  @spec authorize(map() | nil) :: {:ok, User.t()} | {:error, :unauthorized}
  def authorize(actor) do
    case BOActor.current_user(actor) do
      {:ok, %User{role: %{name: "super_admin"}} = user} -> {:ok, user}
      _ -> {:error, :unauthorized}
    end
  end

  @doc "Resolves a user or an explicitly authorized watch to its refresh owner."
  def owner(context, source \\ nil)

  def owner(%{watch_record: %Record{} = record}, source) do
    with {:ok, _claims} <- Provenance.verify(record),
         {:ok, watched_record} <- verified_source(record, record.kind),
         watch_source = ExternalSource.source(watched_record),
         true <- is_nil(source) or source == watch_source,
         true <- Ingestion.watched_source_record?(watched_record) do
      {:ok, %{id: @watch_owner_id}}
    else
      _ -> {:error, :watch_no_longer_active}
    end
  end

  def owner(%{back_office: true, actor: actor}, _source), do: BOActor.current_user(actor)
  def owner(context, _source), do: authorize(context[:actor])

  @doc "Combines authenticated source identity and ancestry with descriptive Record fields."
  @spec identity(map()) :: {:ok, identity()} | {:error, :invalid_source_record}
  def identity(record) when is_map(record) do
    case verified_source(record) do
      {:ok, source} ->
        source = %{
          source
          | name: display_field(record, :name),
            mime_type: display_field(record, :mime_type),
            url: display_field(record, :url)
        }

        {:ok,
         %{
           source: ExternalSource.source(source),
           record: source
         }}

      _ ->
        {:error, :invalid_source_record}
    end
  end

  def identity(_record), do: {:error, :invalid_source_record}

  @doc "Returns the canonical key from a signed file Record, before content or grants are loaded."
  @spec source_key(map()) :: {:ok, String.t()} | {:error, :invalid_source_record}
  def source_key(record, kind \\ :file) do
    with {:ok, source} <- verified_source(record, kind),
         do: {:ok, ExternalSource.source(source)}
  end

  defp verified_source(record, kind \\ :file)

  defp verified_source(record, kind) when is_map(record) do
    ref = Map.get(record, :provenance_ref) || Map.get(record, "provenance_ref")
    signed_kind = Atom.to_string(kind)

    with {:ok,
          %{
            "provider" => provider,
            "config_id" => config_id,
            "provider_record_id" => file_id,
            "kind" => ^signed_kind,
            "parent_ids" => parent_ids
          } = claims} <- Provenance.verify_ref(ref),
         true <- is_binary(provider) and provider not in ["", "local"],
         true <- is_integer(config_id) or (is_binary(config_id) and config_id != ""),
         true <- is_binary(file_id) and file_id != "" do
      source = %Record{
        id: file_id,
        kind: kind,
        parent_id: claims["parent_id"],
        parent_ids: parent_ids,
        attributes: %{"provider" => provider, "config_id" => config_id}
      }

      {:ok, source}
    else
      _ -> {:error, :invalid_source_record}
    end
  end

  defp verified_source(_record, _kind), do: {:error, :invalid_source_record}

  defp display_field(record, key) do
    case Map.get(record, key) || Map.get(record, Atom.to_string(key)) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end
end
