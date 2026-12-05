defmodule Zaq.System.EnrollmentState do
  @moduledoc """
  Stores one authenticated Gateway enrollment record and serializes its cutover
  and revision changes. The Gateway owns the opaque state and its transitions.
  """

  use Ecto.Schema
  import Ecto.Query

  alias Zaq.Repo
  alias Zaq.System.{Config, SecretConfig}

  @legacy_key "system.extension.gateway_state.portal_enrollment_v1"
  @max_bytes 49_152
  @max_revision 9_223_372_036_854_775_807
  @max_read_json_bytes 65_024
  @primary_key {:id, :integer, autogenerate: false}

  schema "gateway_enrollment_state" do
    field :phase, Ecto.Enum, values: [:legacy, :active_empty, :active_present]
    field :revision, :integer
    field :sealed_state, :string, redact: true
  end

  @doc "Reads an authenticated snapshot from the protected profile."
  def read(mode \\ mode()) do
    case load(false) do
      {:ok, %{phase: :legacy}, ""} ->
        {:error, :profile_inactive}

      {:ok, %{phase: :active_empty}, ""} when mode == :protected ->
        {:ok, %{found: false}}

      {:ok, %{phase: :active_present, revision: revision}, state} when mode == :protected ->
        {:ok, %{found: true, revision: Integer.to_string(revision), state: state}}

      _ ->
        {:error, :unavailable}
    end
  end

  @doc "Commits only against the expected revision; nil initializes an active empty record."
  def compare_and_write(expected, state, mode \\ mode())

  def compare_and_write(expected, state, :protected) do
    with {:ok, expected} <- parse_revision(expected),
         true <- valid_state?(state) do
      transact(fn -> write_locked(expected, state) end)
    else
      _ -> {:error, :invalid_argument}
    end
  end

  def compare_and_write(_, _, _), do: {:error, :unavailable}

  @doc "Atomically imports the legacy record or provisions an explicitly fresh profile."
  def activate(source, mode \\ mode())

  def activate(source, :protected) when source in [:fresh, :migrate] do
    transact(fn ->
      with {:ok, %{phase: :legacy} = row, ""} <- load(true),
           {:ok, state} <- legacy_state(source),
           :ok <- activate_row(row, state) do
        Repo.delete_all(from(c in Config, where: c.key == @legacy_key),
          log: false,
          telemetry_event: nil
        )

        :ok
      else
        {:ok, _, _} -> {:error, :already_active}
        error -> error
      end
    end)
  end

  def activate(_, _), do: {:error, :unavailable}

  @doc "Serializes access to the old enrollment key against activation."
  def with_legacy_access(@legacy_key, operation) do
    if mode() == :legacy do
      transact(fn -> legacy_access_locked(operation) end)
    else
      {:error, :unavailable}
    end
  end

  def with_legacy_access(_key, operation), do: operation.()

  @doc "Returns whether the deployment and authenticated record permit the protected profile."
  def available? do
    mode() == :protected and match?({:ok, _}, read(:protected))
  end

  @doc "Returns whether the deployment permits using legacy enrollment state."
  def legacy_allowed?, do: mode() == :legacy

  @doc false
  def seal_marker(phase, revision, state),
    do: SecretConfig.encrypt(state, aad: aad(phase, revision))

  defp write_locked(expected, state) do
    case load(true) do
      {:ok, %{phase: :legacy}, ""} -> {:error, :profile_inactive}
      {:ok, %{revision: ^expected} = row, _} -> advance(row, state)
      {:ok, _, _} -> {:error, :revision_conflict}
      error -> error
    end
  end

  defp legacy_access_locked(operation) do
    case load(true) do
      {:ok, %{phase: :legacy}, ""} -> operation.()
      _ -> {:error, :unavailable}
    end
  end

  defp legacy_state(source) do
    case Repo.get_by(Config, [key: @legacy_key], log: false, telemetry_event: nil) do
      nil when source == :fresh -> {:ok, nil}
      nil -> {:error, :legacy_state_missing}
      _ when source == :fresh -> {:error, :legacy_state_present}
      row -> decrypt_legacy(row.value)
    end
  end

  defp decrypt_legacy(ciphertext) when is_binary(ciphertext) do
    with {:ok, state} <- SecretConfig.decrypt_strict(ciphertext),
         true <- valid_state?(state),
         {:ok, %{"version" => 1}} <- Jason.decode(state) do
      {:ok, state}
    else
      _ -> {:error, :legacy_state_invalid}
    end
  end

  defp decrypt_legacy(_), do: {:error, :legacy_state_invalid}

  defp activate_row(row, nil), do: replace(row, :active_empty, nil, "")

  defp activate_row(row, state), do: replace(row, :active_present, 1, state)

  defp advance(%{revision: @max_revision}, _state), do: {:error, :unavailable}

  defp advance(row, state) do
    next = (row.revision || 0) + 1

    with :ok <- replace(row, :active_present, next, state) do
      {:ok, %{revision: Integer.to_string(next)}}
    end
  end

  defp replace(row, phase, revision, state) do
    with {:ok, sealed} <- seal_marker(phase, revision, state),
         {:ok, _} <-
           row
           |> Ecto.Changeset.change(phase: phase, revision: revision, sealed_state: sealed)
           |> Repo.update(log: false, telemetry_event: nil) do
      :ok
    else
      _ -> {:error, :unavailable}
    end
  end

  defp load(lock?) do
    query = from r in __MODULE__, where: r.id == 1
    query = if lock?, do: from(r in query, lock: "FOR UPDATE"), else: query

    with %__MODULE__{} = row <- Repo.one(query, log: false, telemetry_event: nil),
         {:ok, state} <-
           SecretConfig.decrypt_strict(row.sealed_state, aad: aad(row.phase, row.revision)),
         true <- valid_snapshot?(row, state) do
      {:ok, row, state}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp transact(operation) do
    result =
      Repo.transaction(fn ->
        case operation.() do
          {:error, reason} -> Repo.rollback(reason)
          result -> result
        end
      end)

    case result do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp valid_snapshot?(%{phase: :active_present, revision: revision}, state)
       when is_integer(revision) and revision > 0,
       do: valid_state?(state)

  defp valid_snapshot?(%{phase: phase, revision: nil}, "") when phase in [:legacy, :active_empty],
    do: true

  defp valid_snapshot?(_, _), do: false

  defp valid_state?(state) when is_binary(state) and byte_size(state) in 1..@max_bytes do
    snapshot = %{found: true, revision: Integer.to_string(@max_revision), state: state}

    case Jason.encode(snapshot) do
      {:ok, json} -> byte_size(json) <= @max_read_json_bytes
      _ -> false
    end
  end

  defp valid_state?(_), do: false

  defp parse_revision(nil), do: {:ok, nil}

  defp parse_revision(<<first, _::binary>> = value)
       when first in ?1..?9 and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {revision, ""} when revision <= @max_revision -> {:ok, revision}
      _ -> {:error, :invalid_argument}
    end
  end

  defp parse_revision(_), do: {:error, :invalid_argument}

  defp aad(phase, revision), do: "zaq.gateway-enrollment-state.v1/1/#{phase}/#{revision}"

  defp mode, do: Zaq.Config.get(:zaq, :gateway_enrollment_store_mode, :legacy)
end
