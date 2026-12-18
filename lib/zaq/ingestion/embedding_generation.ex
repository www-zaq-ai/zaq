defmodule Zaq.Ingestion.EmbeddingGeneration do
  @moduledoc "Validates embedding inputs and requests ordered vectors without indexing them."

  alias Zaq.Embedding.Client

  @max_texts 16
  @max_text_bytes 65_536

  @doc "Returns an outcome per input text in request order."
  def generate(%{texts: [_ | _] = texts}) when length(texts) <= @max_texts do
    if Enum.all?(texts, &valid_text?/1) do
      {:ok, %{results: Client.embed_batch(texts)}}
    else
      {:error, :invalid_embedding_text}
    end
  end

  def generate(_request), do: {:error, :invalid_embedding_text}

  defp valid_text?(text) when is_binary(text) do
    byte_size(text) <= @max_text_bytes and String.valid?(text) and String.trim(text) != ""
  end

  defp valid_text?(_text), do: false
end
