defmodule Zaq.Ingestion.DocumentIngestionSummary do
  @moduledoc """
  Reads Back Office progress from the job that owns the current document generation.
  Child jobs supply detected languages and indexing errors, including for chunks
  that never made it into the search index.
  """

  import Ecto.Query

  alias Zaq.Accounts.People
  alias Zaq.Ingestion.{Chunk, Document, FTSBackend, IngestChunkJob, IngestJob, LanguageDetector}
  alias Zaq.Permissions
  alias Zaq.Repo

  @max_errors 50

  @doc "Returns progress for the document's current ingestion run."
  def current(%Document{} = document), do: Map.get(current_many([document]), document.id)

  @doc "Returns progress for the requested sources the actor can read."
  def for_sources(sources, actor) do
    documents =
      Repo.all(
        from document in Document,
          where: document.source in ^sources,
          select:
            struct(document, [
              :id,
              :source,
              :chunk_refresh_id,
              :chunk_refresh_started_at,
              :metadata
            ])
      )
      |> readable_documents(actor)

    summaries = current_many(documents)
    Map.new(documents, &{&1.source, Map.get(summaries, &1.id)})
  end

  defp readable_documents(documents, %{skip_permissions: true}), do: documents

  defp readable_documents(documents, actor) do
    person = actor[:person_id] && People.get_person(actor[:person_id])
    access = Permissions.access(person, :read)

    documents
    |> Enum.map(&{&1, []})
    |> Permissions.list_effective_many()
    |> Enum.filter(fn {_document, grants} -> Permissions.grants_allow?(grants, access) end)
    |> Enum.map(fn {document, _grants} -> document end)
  end

  defp current_many([]), do: %{}

  defp current_many(documents) do
    rows = documents |> Enum.map(& &1.id) |> progress_rows() |> Enum.group_by(& &1.document_id)

    Map.new(documents, fn document ->
      {document.id, current_summary(document, Map.get(rows, document.id, []))}
    end)
  end

  defp current_summary(
         %Document{chunk_refresh_id: id},
         [%{job_id: id} | _] = rows
       )
       when not is_nil(id),
       do: build(rows)

  defp current_summary(
         %Document{chunk_refresh_started_at: nil, chunk_refresh_id: nil} = doc,
         rows
       ) do
    legacy = (doc.metadata || %{})["ingestion"]

    case rows do
      [%{job_id: job_id} | _] ->
        if is_map(legacy) and legacy["job_id"] != job_id, do: legacy, else: build(rows)

      [] ->
        legacy
    end
  end

  defp current_summary(
         %Document{chunk_refresh_id: nil, chunk_refresh_started_at: version},
         [
           %{requested_at: version} | _
         ] = rows
       ),
       do: build(rows)

  defp current_summary(_document, _rows), do: nil

  defp progress_rows(document_ids) do
    current_jobs =
      from job in IngestJob,
        join: document in Document,
        on: document.id == job.document_id,
        where: document.id in ^document_ids,
        where:
          document.chunk_refresh_id == job.id or
            (is_nil(document.chunk_refresh_id) and
               (is_nil(document.chunk_refresh_started_at) or
                  document.chunk_refresh_started_at == job.inserted_at)),
        distinct: job.document_id,
        order_by: [
          desc:
            coalesce(
              is_nil(document.chunk_refresh_started_at) and
                fragment("?->'ingestion'->>'job_id' = ?::text", document.metadata, job.id),
              false
            ),
          desc: job.inserted_at,
          desc: job.id
        ],
        select: %{
          document_id: job.document_id,
          requested_at: document.chunk_refresh_started_at,
          job_id: job.id,
          status: job.status,
          total: job.total_chunks,
          indexed: job.ingested_chunks,
          failed_chunk_indices: job.failed_chunk_indices,
          job_error: job.error,
          updated_at: job.updated_at
        }

    current_jobs
    |> child_progress_query()
    |> with_simple_index_counts(document_ids, Chunk.table_exists?())
    |> Repo.all()
  end

  defp child_progress_query(jobs) do
    from job in subquery(jobs),
      left_join: child in IngestChunkJob,
      on:
        child.ingest_job_id == job.job_id and
          (child.document_id == job.document_id or is_nil(child.document_id)),
      order_by: [asc: child.chunk_index],
      select:
        merge(job, %{
          chunk_index: child.chunk_index,
          child_indexed: not is_nil(child.indexed_at),
          failed: fragment("? = ANY(?)", child.chunk_index, job.failed_chunk_indices),
          error: coalesce(child.error, job.job_error),
          language: fragment("?->>'language'", child.chunk_payload),
          legacy_text:
            fragment(
              "CASE WHEN ?->>'language' IS NULL THEN ?->>'content' END",
              child.chunk_payload,
              child.chunk_payload
            )
        })
  end

  defp with_simple_index_counts(query, _document_ids, false), do: query

  defp with_simple_index_counts(query, document_ids, true) do
    simple_chunks =
      from chunk in Chunk,
        where: chunk.document_id in ^document_ids,
        where:
          chunk.language == "simple" or
            fragment("?->>'search_configuration' = 'simple'", chunk.metadata),
        distinct: true,
        select: map(chunk, [:document_id, :chunk_index])

    from [job, child] in query,
      left_join: chunk in subquery(simple_chunks),
      on:
        chunk.document_id == job.document_id and chunk.chunk_index == child.chunk_index and
          not is_nil(child.indexed_at),
      select_merge: %{simple_indexed: not is_nil(chunk.chunk_index)}
  end

  defp build([job | _] = rows) do
    children = rows |> Enum.reject(&is_nil(&1.chunk_index)) |> Enum.map(&with_detected_language/1)
    failures = Enum.filter(children, & &1.failed)

    %{
      "version" => 1,
      "job_id" => job.job_id,
      "status" => job.status,
      "updated_at" => DateTime.to_iso8601(job.updated_at),
      "total_chunks_detected" => job.total,
      "total_chunks_indexed" => max(job.indexed, Enum.count(children, & &1.child_indexed)),
      "total_chunks_simple_indexed" => Enum.count(children, &(&1[:simple_indexed] == true)),
      "index_backend" => index_backend(),
      "detected_languages" => children |> Enum.map(& &1.language) |> Enum.uniq() |> Enum.sort(),
      "errors" => failures |> Enum.take(@max_errors) |> Enum.map(&chunk_error/1),
      "total_errors" => length(failures)
    }
  end

  defp with_detected_language(%{language: nil, legacy_text: text} = child),
    do: %{child | language: LanguageDetector.detect(text || "")}

  defp with_detected_language(child), do: child

  defp chunk_error(child) do
    %{
      "chunk_index" => child.chunk_index,
      "language" => child.language,
      "stage" => "indexing",
      "code" => "chunk_failed",
      "message" => child.error || "Chunk indexing failed"
    }
  end

  defp index_backend do
    case FTSBackend.impl() do
      FTSBackend.ParadeDB -> "parade_db"
      FTSBackend.Native -> "native"
    end
  end
end
