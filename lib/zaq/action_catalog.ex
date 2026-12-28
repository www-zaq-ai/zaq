defmodule Zaq.ActionCatalog do
  @moduledoc """
  Reads runtime Action entries through the owning service boundary. Native
  Action modules do not need a catalog lookup.
  """

  use Boundary, top_level?: true, deps: [Zaq.Contracts, Zaq.NodeRouter]

  alias Jido.Action.Catalog.Entry
  alias Zaq.Contracts.ExternalAction
  alias Zaq.NodeRouter

  @doc "Whether a key pins a catalog contract across reconnects."
  defdelegate reference?(key), to: ExternalAction

  @doc "Resolves only the selected keys in the active runtime catalog."
  def entries(keys) do
    case Enum.filter(keys, &ExternalAction.catalog_key?/1) do
      [] ->
        []

      candidates ->
        event = ExternalAction.event(:entries, %{keys: candidates})
        event = %{event | opts: Keyword.put(event.opts, :rpc_timeout_ms, 1_500)}

        case NodeRouter.dispatch(event).response do
          {:ok, entries} when is_list(entries) -> entries
          _ -> []
        end
    end
  end

  @doc "Resolves an exact runtime reference for a persisted Action node."
  def resolve_reference(ref) do
    cond do
      reference?(ref) ->
        case entries([ref]) do
          [%Entry{id: ^ref} = entry] -> {:ok, entry}
          _ -> {:error, :unavailable}
        end

      ExternalAction.catalog_key?(ref) ->
        {:error, :invalid_reference}

      true ->
        :not_catalog_reference
    end
  end
end
