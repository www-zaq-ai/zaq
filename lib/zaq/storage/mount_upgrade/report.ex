defmodule Zaq.Storage.MountUpgrade.Report do
  @moduledoc """
  Deterministic, serializable facts and full text for a verified mount-upgrade snapshot.

  Explicit field selection excludes content, opaque handles and arbitrary connector
  settings. The fingerprint covers ownership/config/catalog/grant facts and
  Ingestion's source-coordinate fingerprint, including preserved identities. Human
  text lists every affected tree, entry, orphan, indexed document and grant, with
  separate counts. Building a report performs no persistence or cleanup.
  """

  @producer_key "storage-mount-identity/v1"
  @subject "Storage mount identity upgrade report"
  @entry_fields ~w(id volume relative_path kind parent_id mount_id deleted_at)a
  @grant_fields ~w(id resource_type resource_id person_id team_id access_rights source_key)a
  @document_fields ~w(document_id source references entry_ids reasons grant_ids grant_count)a

  defstruct [:facts, :fingerprint, :subject, :body, :warning?]

  @type t :: %__MODULE__{
          facts: map(),
          fingerprint: String.t(),
          subject: String.t(),
          body: String.t(),
          warning?: boolean()
        }

  @doc "The immutable version-one producer key used by both Storage and Engine report intent."
  def producer_key, do: @producer_key

  @doc "Builds JSON-only facts and complete text from Snapshot.collect/1 output; unresolved sources refuse."
  @spec build(map()) :: {:ok, t()} | {:error, :unresolved_indexed_sources}
  def build(%{indexed: %{unresolved: [_ | _]}}), do: {:error, :unresolved_indexed_sources}

  def build(snapshot) do
    trees = snapshot.classification.trees |> Enum.map(&tree_facts/1) |> ordered()
    ambiguous = Enum.filter(trees, &(&1["status"] == "ambiguous"))

    affected_ids =
      (Enum.flat_map(ambiguous, & &1["entry_ids"]) ++ snapshot.classification.orphan_ids)
      |> Enum.uniq()
      |> Enum.sort()

    facts = %{
      "version" => 1,
      "producer_key" => @producer_key,
      "configs" => snapshot.configs |> Enum.map(&config_facts/1) |> ordered(),
      "entries" => snapshot.entries |> Enum.map(&fields(&1, @entry_fields)) |> ordered(),
      "mounts" => snapshot.mounts |> Enum.map(&fields(&1, [:id, :root_path])) |> ordered(),
      "roots" =>
        snapshot.roots
        |> Enum.map(&fields(&1, [:volume, :config_id, :root_path, :error]))
        |> ordered(),
      "paths" =>
        snapshot.paths
        |> Enum.map(&fields(&1, [:entry_id, :root_path, :relative_path, :kind]))
        |> ordered(),
      "classification" => %{
        "trees" => trees,
        "bound_entry_ids" => Enum.sort(snapshot.classification.bound_entry_ids),
        "orphan_ids" => Enum.sort(snapshot.classification.orphan_ids)
      },
      "storage_grants" => snapshot.storage_grants |> Enum.map(&grant_facts/1) |> ordered(),
      "indexed" => %{
        "documents" => snapshot.indexed.documents |> Enum.map(&document_facts/1) |> ordered(),
        "document_grants" => snapshot.indexed.grants |> Enum.map(&grant_facts/1) |> ordered(),
        "preserved_document_ids" => Enum.sort(snapshot.indexed.preserved_document_ids),
        "source_fingerprint" => snapshot.indexed.source_fingerprint
      },
      "affected_storage_entry_ids" => affected_ids
    }

    affected = affected_facts(facts)
    counts = counts(facts, affected)
    facts = Map.put(facts, "counts", counts)
    {:ok, assemble(facts, affected)}
  end

  @doc "Checks that producer facts, counts, fingerprint and notification text describe the same result."
  @spec valid?(t()) :: boolean()
  def valid?(
        %__MODULE__{facts: %{"version" => 1, "producer_key" => @producer_key} = facts} = report
      ) do
    affected = affected_facts(facts)
    facts["counts"] == counts(facts, affected) and report == assemble(facts, affected)
  end

  def valid?(_report), do: false

  defp assemble(facts, affected) do
    %__MODULE__{
      facts: facts,
      fingerprint: fingerprint(facts),
      subject: @subject,
      body: body(facts["counts"], affected),
      warning?: facts["affected_storage_entry_ids"] != [] or affected["indexed_documents"] != []
    }
  end

  @doc "Hashes canonical JSON facts independently of map enumeration order."
  @spec fingerprint(map()) :: String.t()
  def fingerprint(facts),
    do: :sha256 |> :crypto.hash(canonical_json(facts)) |> Base.encode16(case: :lower)

  defp fields(row, keys), do: row |> Map.take(keys) |> json_value()

  defp config_facts(config) do
    config
    |> fields([:id, :kind, :enabled, :archived_at, :default_volume])
    |> Map.put(
      "volumes",
      config.volumes |> Enum.map(&Map.take(&1, ["name", "path"])) |> ordered()
    )
  end

  defp tree_facts(tree) do
    tree
    |> fields([:volume, :status, :reason, :root_path])
    |> Map.put("entry_ids", Enum.sort(tree.entry_ids))
    |> Map.put(
      "candidates",
      tree.candidates
      |> Enum.map(&fields(&1, [:volume, :config_id, :root_path, :error]))
      |> ordered()
    )
    |> Map.put("conflicts", tree.conflicts |> Enum.map(&conflict_facts/1) |> ordered())
  end

  defp conflict_facts(conflict) do
    %{
      "relative_path" => conflict.relative_path,
      "entry_ids" => Enum.sort(conflict.entry_ids),
      "mounted_entry_ids" => Enum.sort(conflict.mounted_entry_ids)
    }
  end

  defp grant_facts(grant) do
    grant
    |> fields(@grant_fields)
    |> Map.update!("access_rights", &(Enum.uniq(&1) |> Enum.sort()))
  end

  defp document_facts(document) do
    document
    |> fields(@document_fields)
    |> Map.put(
      "references",
      document.references |> Enum.map(&fields(&1, [:provider, :config_id, :file_id])) |> ordered()
    )
    |> Map.update!("entry_ids", &Enum.sort/1)
    |> Map.update!("reasons", &Enum.sort/1)
    |> Map.update!("grant_ids", &Enum.sort/1)
  end

  defp affected_facts(facts) do
    ids = MapSet.new(facts["affected_storage_entry_ids"])

    %{
      "trees" => Enum.filter(facts["classification"]["trees"], &(&1["status"] == "ambiguous")),
      "entries" => Enum.filter(facts["entries"], &MapSet.member?(ids, &1["id"])),
      "orphans" => facts["classification"]["orphan_ids"],
      "storage_grants" =>
        Enum.filter(facts["storage_grants"], &MapSet.member?(ids, &1["resource_id"])),
      "indexed_documents" => facts["indexed"]["documents"],
      "document_grants" => facts["indexed"]["document_grants"]
    }
  end

  defp counts(facts, affected) do
    %{
      "affected_tree_count" => length(affected["trees"]),
      "affected_entry_count" => length(affected["entries"]),
      "orphan_count" => length(affected["orphans"]),
      "storage_grant_count" => length(affected["storage_grants"]),
      "indexed_document_count" => length(affected["indexed_documents"]),
      "document_grant_count" => length(affected["document_grants"]),
      "preserved_entry_count" => length(facts["entries"]) - length(affected["entries"])
    }
  end

  defp body(counts, affected) do
    """
    Storage mount identity upgrade

    Affected trees: #{counts["affected_tree_count"]}
    Affected storage entries: #{counts["affected_entry_count"]}
    Orphan identities: #{counts["orphan_count"]}
    Storage grants: #{counts["storage_grant_count"]}
    Indexed documents: #{counts["indexed_document_count"]}
    Document grants: #{counts["document_grant_count"]}

    Affected facts:
    """ <> Jason.encode!(affected, pretty: true)
  end

  defp ordered(rows), do: Enum.sort_by(rows, &canonical_json/1)
  defp json_value(%DateTime{} = value), do: DateTime.to_iso8601(value)

  defp json_value(value) when is_map(value),
    do: Map.new(value, fn {key, value} -> {to_string(key), json_value(value)} end)

  defp json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)
  defp json_value(value) when value in [nil, true, false], do: value
  defp json_value(value) when is_atom(value), do: Atom.to_string(value)
  defp json_value(value), do: value

  defp canonical_json(value) when is_map(value) do
    members =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, value} -> [Jason.encode!(key), ":", canonical_json(value)] end)

    ["{", Enum.intersperse(members, ","), "}"]
  end

  defp canonical_json(value) when is_list(value),
    do: ["[", Enum.intersperse(Enum.map(value, &canonical_json/1), ","), "]"]

  defp canonical_json(value), do: Jason.encode!(value)
end
