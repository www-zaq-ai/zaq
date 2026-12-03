defmodule ZaqWeb.PreviewReference do
  @moduledoc """
  Viewer-bound BO preview references. The source is looked up again at redemption.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.ExternalSource
  alias ZaqWeb.Endpoint

  @salt "bo-preview-reference"
  @max_age_seconds 15 * 60

  @spec sign_record(Record.t(), map()) :: String.t() | nil
  def sign_record(%Record{} = record, current_user) do
    with true <- ExternalSource.external?(record) or is_binary(record.materialization_handle),
         id when not is_nil(id) <- user_id(current_user),
         source when is_binary(source) and source != "" <- source(record) do
      Phoenix.Token.sign(Endpoint, @salt, %{
        "v" => 2,
        "type" => "record",
        "user_id" => id,
        "source" => source
      })
    else
      _ -> nil
    end
  end

  def sign_record(_record, _current_user), do: nil

  @spec verify(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def verify(token, current_user) when is_binary(token) do
    with {:ok, %{"user_id" => token_user_id} = payload} when not is_nil(token_user_id) <-
           Phoenix.Token.verify(Endpoint, @salt, token, max_age: @max_age_seconds),
         true <- token_user_id == user_id(current_user) || {:error, :invalid_preview_reference} do
      {:ok, payload}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_preview_reference}
    end
  end

  def verify(_token, _current_user), do: {:error, :invalid_preview_reference}

  defp source(%Record{} = record) do
    if ExternalSource.external?(record) do
      ExternalSource.source(record)
    else
      attr(record, "source") || record.path || record.id
    end
  end

  defp attr(%Record{attributes: attrs}, key) when is_map(attrs), do: Map.get(attrs, key)
  defp attr(_record, _key), do: nil

  defp user_id(%{id: id}), do: id
  defp user_id(%{"id" => id}), do: id
  defp user_id(_user), do: nil
end
