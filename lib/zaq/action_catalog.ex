defmodule Zaq.ActionCatalog do
  @moduledoc """
  Discovers and resolves runtime Action contracts through the owning service
  boundary. Native Action modules do not need a catalog lookup.
  """

  use Boundary, top_level?: true, deps: [Zaq.Contracts, Zaq.NodeRouter]

  alias Jido.Action.Catalog.Entry
  alias Zaq.Contracts.ExternalAction
  alias Zaq.NodeRouter

  @doc "Whether a key pins a catalog contract across reconnects."
  defdelegate reference?(key), to: ExternalAction

  @doc """
  Lists available external Actions for a trusted, current BO administrator.

  Returns display metadata and opaque references. An empty catalog is distinct
  from an unavailable provider or an unauthorized actor. Browsing grants no
  execution access.
  """
  def browse(actor) do
    case request(:browse, %{}, actor) do
      {:ok, actions} when is_list(actions) -> {:ok, actions}
      {:error, :action_not_authorized} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  @doc "Resolves only the selected keys in the active runtime catalog."
  def entries([]), do: []

  def entries(keys) do
    case lookup(keys) do
      {:ok, entries} -> entries
      {:error, :unavailable} -> []
    end
  end

  defp lookup(keys) do
    case request(:entries, %{keys: keys}, nil) do
      {:ok, entries} when is_list(entries) -> {:ok, entries}
      _ -> {:error, :unavailable}
    end
  end

  defp request(operation, params, actor) do
    event = ExternalAction.event(operation, params, actor)
    event = %{event | opts: Keyword.put(event.opts, :rpc_timeout_ms, 1_500)}

    NodeRouter.dispatch(event).response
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
