defmodule Zaq.System.Config do
  @moduledoc """
  Ecto schema for persistent system configuration key-value entries.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Zaq.Repo
  alias Zaq.System.SecretConfig

  @gateway_state_key "system.extension.gateway_state"
  @max_gateway_entries 64
  @max_gateway_storage_bytes 4 * 1024 * 1024
  @max_gateway_value_bytes 128 * 1024
  @max_revision 9_007_199_254_740_991
  @private_query [log: false, telemetry_event: nil]

  schema "system_configs" do
    field :key, :string
    field :value, :string

    timestamps()
  end

  def changeset(config, attrs) do
    config
    |> cast(attrs, [:key, :value])
    |> validate_required([:key])
    |> unique_constraint(:key)
  end

  @doc "Reserved database key for the authenticated gateway's settings."
  def gateway_state_key, do: @gateway_state_key

  @doc "Reads an installation-scoped gateway setting, decrypting it when stored encrypted."
  @spec read_gateway_setting(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_gateway_setting(key, opts \\ []) do
    with :ok <- validate_gateway_key(key),
         {:ok, entries} <- gateway_entries(Repo.one(gateway_state_query(), @private_query)) do
      case Map.fetch(entries, key) do
        :error ->
          {:ok, %{found: false}}

        {:ok, entry} ->
          read_gateway_entry(entry, opts)
      end
    end
  end

  @doc "Creates a gateway setting at revision zero, or updates it at its expected revision."
  @spec write_gateway_setting(String.t(), String.t(), boolean(), non_neg_integer(), keyword()) ::
          {:ok, pos_integer()} | {:error, term()}
  def write_gateway_setting(key, value, encrypted, expected_revision, opts \\ []) do
    with :ok <- validate_gateway_key(key),
         :ok <- validate_gateway_write(value, encrypted, expected_revision),
         {:ok, stored_value} <- encode_gateway_value(value, encrypted, opts) do
      Repo.transact(fn ->
        persist_gateway_entry(key, stored_value, encrypted, expected_revision)
      end)
    end
  end

  defp validate_gateway_key(key) when is_binary(key) and byte_size(key) in 1..128 do
    if Regex.match?(~r/\A[a-z0-9][a-z0-9_.-]*\z/, key), do: :ok, else: {:error, :invalid_key}
  end

  defp validate_gateway_key(_key), do: {:error, :invalid_key}

  defp validate_gateway_write(value, encrypted, revision)
       when is_binary(value) and byte_size(value) <= @max_gateway_value_bytes and
              is_boolean(encrypted) and is_integer(revision) and revision in 0..@max_revision do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= @max_gateway_value_bytes -> :ok
      _ -> {:error, :invalid_setting}
    end
  end

  defp validate_gateway_write(_value, _encrypted, _revision), do: {:error, :invalid_setting}

  defp encode_gateway_value(value, false, _opts), do: {:ok, value}
  defp encode_gateway_value(value, true, opts), do: SecretConfig.encrypt(value, opts)

  defp read_gateway_entry(
         %{"value" => stored, "encrypted" => encrypted, "revision" => revision},
         opts
       )
       when is_binary(stored) and is_boolean(encrypted) and revision in 1..@max_revision do
    with {:ok, value} <- decode_gateway_value(stored, encrypted, opts) do
      {:ok, %{found: true, value: value, encrypted: encrypted, revision: revision}}
    end
  end

  defp read_gateway_entry(_entry, _opts), do: {:error, :invalid_setting}

  defp decode_gateway_value(value, false, _opts), do: {:ok, value}
  defp decode_gateway_value(value, true, opts), do: SecretConfig.decrypt_strict(value, opts)

  defp gateway_entries(nil), do: {:ok, %{}}

  defp gateway_entries(%__MODULE__{value: value})
       when is_binary(value) and byte_size(value) <= @max_gateway_storage_bytes do
    case Jason.decode(value) do
      {:ok, entries} when is_map(entries) -> {:ok, entries}
      _ -> {:error, :invalid_setting}
    end
  end

  defp gateway_entries(_record), do: {:error, :invalid_setting}

  defp persist_gateway_entry(key, value, encrypted, expected_revision) do
    with {:ok, _} <- ensure_gateway_state_row(),
         record = Repo.one!(lock(gateway_state_query(), "FOR UPDATE"), @private_query),
         {:ok, entries} <- gateway_entries(record),
         {:ok, revision} <- next_gateway_revision(Map.fetch(entries, key), expected_revision),
         entry = %{value: value, encrypted: encrypted, revision: revision},
         {:ok, encoded} <- encode_gateway_entries(Map.put(entries, key, entry)) do
      case Repo.update(changeset(record, %{value: encoded}), @private_query) do
        {:ok, _} -> {:ok, revision}
        {:error, _} -> {:error, :persistence_failed}
      end
    end
  end

  defp gateway_state_query,
    do: from(config in __MODULE__, where: config.key == @gateway_state_key)

  # A single locked settings row keeps both revision and quota checks atomic
  # across Engine nodes, including the first concurrent write.
  defp ensure_gateway_state_row do
    %__MODULE__{}
    |> changeset(%{key: @gateway_state_key, value: "{}"})
    |> Repo.insert([on_conflict: :nothing, conflict_target: :key] ++ @private_query)
    |> case do
      {:ok, _} = success -> success
      {:error, _} -> {:error, :persistence_failed}
    end
  end

  defp next_gateway_revision(:error, 0), do: {:ok, 1}

  defp next_gateway_revision({:ok, %{"revision" => revision}}, revision)
       when is_integer(revision) and revision > 0 and revision < @max_revision,
       do: {:ok, revision + 1}

  defp next_gateway_revision(_entry, _expected_revision), do: {:error, :revision_conflict}

  defp encode_gateway_entries(entries) when map_size(entries) <= @max_gateway_entries do
    case Jason.encode(entries) do
      {:ok, encoded} when byte_size(encoded) <= @max_gateway_storage_bytes -> {:ok, encoded}
      _ -> {:error, :storage_limit}
    end
  end

  defp encode_gateway_entries(_entries), do: {:error, :storage_limit}
end
