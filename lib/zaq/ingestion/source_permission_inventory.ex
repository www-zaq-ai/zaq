defmodule Zaq.Ingestion.SourcePermissionInventory do
  @moduledoc """
  Associates indexed documents and their grants with classified source identities.

  A snapshot supplies `providers` and `entries`, including an explicit provider
  scope when the catalog is empty. Each entry supplies `entry_id` (UUID), `provider`, `status`
  (`:unambiguous` or `:ambiguous`), `reason`, `references` (config/file coordinates)
  and `legacy_sources` (exact qualified persisted source strings). Storage owns
  root resolution and classification; this query only propagates those results.
  UUID references remain global within their provider even if a config is gone.
  Historical path references require explicit coordinates, never basename guesses.

  The result separates affected document report rows, all their permission rows,
  clean document IDs and unresolved evidence. It contains no indexed content or
  opaque handles. `source_fingerprint` hashes persisted source coordinates across
  the scan, including clean sources, without hashing content or opaque metadata.
  Reads are bounded, but the complete inventory stays in memory
  for the upgrade's atomic report. Callers must freeze writers and revalidate it
  before using `Permissions.revoke/3` in the coordinated cleanup transaction.
  """

  import Ecto.Query

  alias Zaq.Ingestion.{Document, ExternalSource}
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Repo

  @batch_size 500

  @doc "Returns the complete indexed-permission inventory without changing any persisted data."
  @spec inventory(term()) :: {:ok, map()} | {:error, term()}
  def inventory(classification) do
    with {:ok, index} <- classification_index(classification) do
      Repo.transaction(fn ->
        from(d in Document, order_by: d.id, select: map(d, [:id, :source, :metadata]))
        |> Repo.stream(max_rows: @batch_size)
        |> Enum.reduce(empty_inventory(), &inventory_document(&1, index, &2))
        |> include_grants()
      end)
    end
  end

  defp classification_index(%{providers: providers, entries: entries})
       when is_list(providers) and providers != [] and is_list(entries) do
    entries = Enum.uniq(entries)

    if Enum.all?(providers, &valid_provider?/1) and Enum.all?(entries, &valid_entry?/1) and
         Enum.all?(entries, &(&1.provider in providers)) and unique_identities?(entries) do
      index = %{providers: MapSet.new(providers), identities: %{}, references: %{}, legacy: %{}}
      {:ok, Enum.reduce(entries, index, &index_entry/2)}
    else
      {:error, :invalid_source_classification}
    end
  end

  defp classification_index(_classification), do: {:error, :invalid_source_classification}

  defp valid_entry?(%{
         entry_id: id,
         provider: provider,
         status: status,
         reason: _reason,
         references: references,
         legacy_sources: sources
       }) do
    match?({:ok, ^id}, Ecto.UUID.cast(id)) and valid_provider?(provider) and
      status in [:unambiguous, :ambiguous] and
      is_list(references) and Enum.all?(references, &valid_reference?/1) and
      is_list(sources) and Enum.all?(sources, &qualified_source?/1)
  end

  defp valid_entry?(_entry), do: false

  defp valid_reference?(%{config_id: config_id, file_id: file_id}),
    do: valid_config_id?(config_id) and nonempty_string?(file_id)

  defp valid_reference?(_reference), do: false
  defp valid_config_id?(id), do: nonempty_string?(id) or (is_integer(id) and id > 0)
  defp nonempty_string?(value), do: is_binary(value) and value != ""

  defp valid_provider?(provider),
    do: nonempty_string?(provider) and not String.contains?(provider, "/")

  defp qualified_source?(source), do: nonempty_string?(source) and String.contains?(source, "/")

  defp unique_identities?(entries) do
    identities = Enum.map(entries, & &1.entry_id)
    length(Enum.uniq(identities)) == length(entries)
  end

  defp index_entry(entry, index) do
    references =
      Enum.reduce(entry.references, index.references, fn reference, references ->
        key = {entry.provider, to_string(reference.config_id), reference.file_id}
        Map.update(references, key, [entry], &[entry | &1])
      end)

    legacy =
      Enum.reduce(entry.legacy_sources, index.legacy, fn source, legacy ->
        Map.update(legacy, source, [entry], &[entry | &1])
      end)

    %{
      providers: MapSet.put(index.providers, entry.provider),
      identities: Map.put(index.identities, {entry.provider, entry.entry_id}, entry),
      references: references,
      legacy: legacy
    }
  end

  defp empty_inventory,
    do: %{
      documents: [],
      unresolved: [],
      preserved_document_ids: [],
      source_digest: :crypto.hash_init(:sha256)
    }

  defp inventory_document(document, index, inventory) do
    {references, errors, external?} = document_references(document, index)
    coordinates = Enum.map(references, &[&1.provider, &1.config_id, &1.file_id])
    source_fact = Jason.encode!([document.id, document.source, coordinates, Enum.sort(errors)])

    inventory = %{
      inventory
      | source_digest: :crypto.hash_update(inventory.source_digest, source_fact)
    }

    entries =
      (Map.get(index.legacy, document.source, []) ++
         Enum.flat_map(references, &reference_entries(&1, index)))
      |> Enum.uniq_by(& &1.entry_id)
      |> Enum.sort_by(& &1.entry_id)

    relevant? =
      entries != [] or errors != [] or
        Enum.any?(references, &MapSet.member?(index.providers, &1.provider))

    errors = if relevant?, do: reference_errors(references, entries, errors, index), else: []
    row = report_row(document, references, entries, errors)
    collect_document(row, entries, external?, inventory)
  end

  defp collect_document(row, entries, external?, inventory) do
    cond do
      Enum.any?(entries, &(&1.status == :ambiguous)) ->
        %{inventory | documents: [row | inventory.documents]}

      length(entries) == 1 and row.reasons == [] ->
        %{
          inventory
          | preserved_document_ids: [row.document_id | inventory.preserved_document_ids]
        }

      entries != [] or row.reasons != [] ->
        %{inventory | unresolved: [row | inventory.unresolved]}

      external? ->
        inventory

      true ->
        reason =
          if qualified_source?(row.source),
            do: :unmatched_legacy_source,
            else: :unqualified_legacy_source

        %{inventory | unresolved: [%{row | reasons: [reason]} | inventory.unresolved]}
    end
  end

  defp document_references(document, index) do
    {source_refs, source_errors, external?} = source_references(document.source)
    {metadata_refs, metadata_errors} = metadata_references(document.metadata)
    references = Enum.sort(Enum.uniq(source_refs ++ metadata_refs))
    metadata_provider = Map.get(document.metadata || %{}, "provider")

    relevant? =
      Map.has_key?(index.legacy, document.source) or
        Enum.any?(references, &MapSet.member?(index.providers, &1.provider)) or
        MapSet.member?(index.providers, metadata_provider) or
        targeted_source?(document.source, index.providers)

    errors =
      if relevant? or (not external? and is_nil(metadata_provider)),
        do: source_errors ++ metadata_errors,
        else: []

    {references, errors, external? or nonempty_string?(metadata_provider)}
  end

  defp targeted_source?(source, providers) when is_binary(source) do
    Enum.any?(
      providers,
      &(source == "data_source/#{&1}" or String.starts_with?(source, "data_source/#{&1}/"))
    )
  end

  defp targeted_source?(_source, _providers), do: false

  defp source_references(source) do
    case ExternalSource.parse_source(source) do
      {:ok, reference} ->
        {[reference], [], true}

      {:error, :invalid_source_reference} ->
        {[], [:invalid_source_reference], true}

      {:error, :not_external_source} ->
        {[], [], false}
    end
  end

  defp metadata_references(metadata) when is_map(metadata) do
    provider = Map.get(metadata, "provider")
    config_id = Map.get(metadata, "provider_config_id")
    file_id = Map.get(metadata, "provider_file_id")

    cond do
      Enum.all?([provider, config_id, file_id], &is_nil/1) ->
        {[], []}

      nonempty_string?(provider) and valid_config_id?(config_id) and nonempty_string?(file_id) ->
        {[%{provider: provider, config_id: to_string(config_id), file_id: file_id}], []}

      true ->
        {[], [:invalid_source_metadata]}
    end
  end

  defp metadata_references(_metadata), do: {[], []}

  defp reference_entries(reference, index) do
    identity = Map.get(index.identities, {reference.provider, reference.file_id})

    scoped =
      Map.get(index.references, {reference.provider, reference.config_id, reference.file_id}, [])

    if identity, do: [identity | scoped], else: scoped
  end

  defp reference_errors(references, entries, errors, index) do
    errors =
      if Enum.any?(references, &(reference_entries(&1, index) == [])),
        do: [:unmatched_source_reference | errors],
        else: errors

    if length(entries) > 1 or length(Enum.uniq_by(references, & &1.provider)) > 1,
      do: [:conflicting_source_references | errors],
      else: errors
  end

  defp report_row(document, references, entries, errors) do
    reasons =
      entries
      |> Enum.filter(&(&1.status == :ambiguous))
      |> Enum.map(& &1.reason)
      |> Kernel.++(errors)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      document_id: document.id,
      source: document.source,
      references: references,
      entry_ids: Enum.map(entries, & &1.entry_id),
      reasons: reasons
    }
  end

  defp include_grants(inventory) do
    documents = Enum.reverse(inventory.documents)

    grants =
      documents
      |> Enum.map(&to_string(&1.document_id))
      |> Enum.chunk_every(@batch_size)
      |> Enum.flat_map(fn ids ->
        Repo.all(
          from(p in ResourcePermission,
            where: p.resource_type == "document" and p.resource_id in ^ids
          )
        )
      end)
      |> Enum.sort_by(& &1.id)

    grants_by_document = Enum.group_by(grants, & &1.resource_id)

    documents =
      Enum.map(documents, fn document ->
        grant_ids =
          Enum.map(Map.get(grants_by_document, to_string(document.document_id), []), & &1.id)

        Map.merge(document, %{grant_ids: grant_ids, grant_count: length(grant_ids)})
      end)

    %{
      documents: documents,
      grants: grants,
      unresolved: Enum.reverse(inventory.unresolved),
      preserved_document_ids: Enum.reverse(inventory.preserved_document_ids),
      document_count: length(documents),
      grant_count: length(grants),
      source_fingerprint:
        inventory.source_digest |> :crypto.hash_final() |> Base.encode16(case: :lower)
    }
  end
end
