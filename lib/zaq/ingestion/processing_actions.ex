defmodule Zaq.Ingestion.ProcessingActions do
  @moduledoc "Runs validated processing Actions with ingestion-owned retry and logging policies."

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Ingestion.{EmbeddedChunkStorage, EmbeddingGeneration}

  @doc "Embeds the prepared text and pairs the vector with its original chunk."
  def embed(%{chunk_index: index, embedding_input: text} = chunk) do
    with {:ok, %{results: [result]}} <- EmbeddingGeneration.generate(%{texts: [text]}),
         {:ok, embedding} <- embedding(result, index) do
      {:ok, %{chunk: Map.delete(chunk, :embedding_input), embedding: embedding}}
    end
  end

  @doc "Stores the embedded chunk at its original index."
  def store(attempt_id, item, context, setup) do
    params = Map.merge(setup, %{attempt_id: attempt_id, items: [item]})

    with {:ok, %{document_id: id, results: [result]}} <-
           EmbeddedChunkStorage.store(params, context) do
      case result do
        %{status: status} when status in ["stored", "already_stored"] -> {:ok, id}
        %{error: error} -> {:error, reason(error)}
      end
    end
  end

  defp embedding(%{status: "ok"} = result, index) do
    {:ok, result |> Map.take([:vector, :model, :dimension]) |> Map.put(:chunk_index, index)}
  end

  defp embedding(
         %{error: "rate_limited", retry_after_seconds: delay, http_status: status},
         _index
       ),
       do: {:error, {:rate_limited, delay, %{status: status}}}

  defp embedding(%{error: error}, _index), do: {:error, reason(error)}

  defp reason("stale_refresh"), do: :stale_refresh
  defp reason("dimension_mismatch"), do: :dimension_mismatch
  defp reason("invalid_dimension"), do: :dimension_mismatch
  defp reason("unauthorized"), do: :unauthorized
  defp reason(error), do: error

  @doc "Executes a processing Action without logging its payload or retrying inside the worker."
  def execute(action, params, context) do
    case ActionContract.execute(action, params, context,
           timeout: 0,
           max_retries: 0,
           telemetry: :silent,
           trace_payload: false
         ) do
      {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: reason}}} ->
        {:error, reason}

      {:error, %Jido.Action.Error.ExecutionFailureError{message: message}} ->
        {:error, message}

      result ->
        result
    end
  end
end
