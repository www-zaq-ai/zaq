defmodule Zaq.Engine.Extension.ProviderContracts do
  @moduledoc """
  Retains accepted provider contracts independently of the live catalog.
  Pins cover exact keys and versions for this ZAQ database and grant no access.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Zaq.Engine.Extension.ProviderCatalog
  alias Zaq.Repo

  @max_contracts 4_096
  @ledger_id 1
  @primary_key {:id, :integer, autogenerate: false}
  @derive {Inspect, except: [:contracts]}
  schema "extension_provider_contracts" do
    field :contracts, :map, default: %{}
  end

  @doc "Pins an entire validated snapshot or rejects it without retaining any new contracts."
  def pin(%ProviderCatalog{entries: entries}) when map_size(entries) == 0, do: :ok

  def pin(%ProviderCatalog{entries: entries}) do
    observed =
      Map.new(entries, fn {key, entry} ->
        digest =
          entry
          |> ProviderCatalog.contract()
          |> :erlang.term_to_binary([:deterministic])
          |> then(&:crypto.hash(:sha256, &1))
          |> Base.encode16(case: :lower)

        {"#{key}:#{entry.version}", digest}
      end)

    case Repo.transact(fn -> pin_locked(observed) end) do
      {:ok, _pins} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :resource_exhausted}
  end

  defp pin_locked(observed) do
    Repo.insert_all(__MODULE__, [%{id: @ledger_id, contracts: %{}}],
      on_conflict: :nothing,
      conflict_target: :id
    )

    pins =
      Repo.one!(
        from pins in __MODULE__,
          where: pins.id == @ledger_id,
          lock: "FOR UPDATE"
      )

    contracts = Map.merge(pins.contracts, observed)

    cond do
      Enum.any?(observed, fn {key, digest} -> Map.get(pins.contracts, key, digest) != digest end) ->
        {:error, :invalid_envelope}

      map_size(contracts) > max(@max_contracts, map_size(pins.contracts)) ->
        {:error, :resource_exhausted}

      true ->
        pins
        |> Ecto.Changeset.change(contracts: contracts)
        |> Repo.update()
    end
  end
end
