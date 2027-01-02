defmodule Zaq.Engine.Extension.ProviderContracts do
  @moduledoc """
  Retains accepted provider contracts independently of the live catalog.
  Pins cover exact keys and versions for this ZAQ database and grant no access.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Zaq.Accounts.PeoplePermissions
  alias Zaq.Engine.Extension.ProviderCatalog
  alias Zaq.Repo

  @max_contracts 4_096
  @ledger_id 1
  @primary_key {:id, :integer, autogenerate: false}
  @derive {Inspect, except: [:contracts]}
  schema "extension_provider_contracts" do
    field :contracts, :map, default: %{}
    field :publication_generation, :integer, default: 0
  end

  @doc "Pins an entire validated snapshot or rejects it without retaining any new contracts."
  def pin(%ProviderCatalog{entries: entries}) when map_size(entries) == 0, do: :ok

  def pin(%ProviderCatalog{entries: entries}) do
    transact(fn -> pin_locked(lock_ledger(), fingerprints(entries)) end)
  end

  @doc "Allocates an ordering token before a stream can publish. It is not a permission identity."
  def publication_generation do
    %{rows: [[generation]]} =
      Repo.query!("SELECT nextval('extension_provider_publication_generation')")

    generation
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] -> nil
  end

  @doc "Pins contracts and reconciles a verified authoritative snapshot in one transaction."
  def publish(%ProviderCatalog{authoritative?: true} = catalog, generation)
      when is_integer(generation) and generation > 0 do
    observed = fingerprints(catalog.entries)
    transact(fn -> publish_locked(lock_ledger(), generation, observed, catalog.permissions) end)
  end

  def publish(%ProviderCatalog{}, _generation), do: {:error, :resource_exhausted}

  @doc "Checks that the stream still holds the most recent accepted publication generation."
  def current_publication?(generation) when is_integer(generation) and generation > 0 do
    Repo.exists?(
      from led in __MODULE__,
        where: led.id == @ledger_id and led.publication_generation == ^generation
    )
  end

  def current_publication?(_generation), do: false

  defp publish_locked(ledger, generation, observed, permissions) do
    with true <- generation >= ledger.publication_generation,
         {:ok, pinned} <- pin_locked(ledger, observed, generation),
         {:ok, _} <- PeoplePermissions.replace_external_definitions(Map.values(permissions)) do
      {:ok, pinned}
    else
      false -> {:error, :invalid_envelope}
      {:error, %Ecto.Changeset{}} -> {:error, :invalid_envelope}
      {:error, _} = error -> error
    end
  end

  defp transact(fun) do
    case Repo.transact(fun) do
      {:ok, _pins} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :resource_exhausted}
  end

  defp lock_ledger do
    Repo.insert_all(__MODULE__, [%{id: @ledger_id, contracts: %{}}],
      on_conflict: :nothing,
      conflict_target: :id
    )

    Repo.one!(from pins in __MODULE__, where: pins.id == @ledger_id, lock: "FOR UPDATE")
  end

  defp pin_locked(pins, observed, generation \\ nil) do
    contracts = Map.merge(pins.contracts, observed)

    cond do
      Enum.any?(observed, fn {key, digest} -> Map.get(pins.contracts, key, digest) != digest end) ->
        {:error, :invalid_envelope}

      map_size(contracts) > max(@max_contracts, map_size(pins.contracts)) ->
        {:error, :resource_exhausted}

      true ->
        pins
        |> Ecto.Changeset.change(
          contracts: contracts,
          publication_generation: generation || pins.publication_generation
        )
        |> Repo.update()
    end
  end

  defp fingerprints(entries) do
    Map.new(entries, fn {key, entry} ->
      digest =
        entry
        |> ProviderCatalog.contract()
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      {"#{key}:#{entry.version}", digest}
    end)
  end
end
