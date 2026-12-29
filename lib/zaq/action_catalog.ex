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
  def entries([]), do: []

  def entries(keys) do
    case lookup(keys) do
      {:ok, entries} -> entries
      {:error, :unavailable} -> []
    end
  end

  defp lookup(keys) do
    event = ExternalAction.event(:entries, %{keys: keys})
    event = %{event | opts: Keyword.put(event.opts, :rpc_timeout_ms, 1_500)}

    case NodeRouter.dispatch(event).response do
      {:ok, entries} when is_list(entries) -> {:ok, entries}
      _ -> {:error, :unavailable}
    end
  end

  @doc "Resolves an exact reference or a unique live catalog alias."
  def resolve(key) when is_binary(key) do
    case resolve_reference(key) do
      :not_catalog_reference ->
        case entries([key]) do
          [%Entry{} = entry] -> {:ok, entry}
          _ -> {:error, {:unknown_action, key}}
        end

      result ->
        result
    end
  end

  @doc "Resolves an exact runtime reference for a persisted Action node."
  def resolve_reference(ref) do
    if reference?(ref) do
      case lookup([ref]) do
        {:ok, [%Entry{id: ^ref} = entry]} -> {:ok, entry}
        {:ok, _} -> {:error, {:unknown_action, ref}}
        {:error, :unavailable} = error -> error
      end
    else
      :not_catalog_reference
    end
  end
end
