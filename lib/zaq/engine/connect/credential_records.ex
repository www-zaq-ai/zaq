defmodule Zaq.Engine.Connect.CredentialRecords do
  @moduledoc """
  Row storage for an already authorized connector credential.

  CredentialDocuments holds the connector and credential locks and the usable
  canonical grant for the whole transaction. The encrypted grant contains a
  random index secret. Each record has a keyed address digest, keyed value
  digest and authenticated encryption containing its original key and value.

  Whole-namespace and account clears require the caller's exclusive connector
  lock. Other operations share the connector lock, and conflicting writes
  serialize only on their individual record. Batches use a stable lock order.
  """

  import Ecto.Query

  alias Zaq.Engine.Connect.{CredentialRecord, Grant, MutationEvents}
  alias Zaq.Repo
  alias Zaq.System.SecretConfig
  alias Zaq.Types.EncryptedString

  @doc "Creates the grant material that canonical persistence encrypts to protect record addresses."
  @spec initial_document() :: String.t()
  def initial_document do
    Jason.encode!(%{version: 2, index_key: Base.encode64(:crypto.strong_rand_bytes(32))})
  end

  @doc "Executes a validated operation within the caller-owned authorization transaction."
  @spec execute(pos_integer(), Grant.t(), map()) ::
          :ok | :error | {:ok, binary() | [String.t()]}
  def execute(credential_id, grant, request) do
    secret = index_key(grant.api_key)
    records = from r in CredentialRecord, where: r.credential_id == ^credential_id
    {result, changed?} = operate(records, credential_id, secret, request)

    if changed?, do: MutationEvents.notify_dependency(grant, "grant_replaced")
    result
  end

  defp index_key(document) do
    with {:ok, %{"version" => 2, "index_key" => encoded} = marker}
         when map_size(marker) == 2 and is_binary(encoded) <-
           Jason.decode(document),
         {:ok, <<key::binary-size(32)>>} <- Base.decode64(encoded) do
      key
    else
      _ -> Repo.rollback(:corrupt_document)
    end
  end

  defp operate(records, _, secret, %{op: :get, namespace: namespace, key: key}) do
    query = address(records, namespace, digest_key(secret, namespace, key))

    case Repo.one(query) do
      nil ->
        {:error, false}

      record ->
        {^key, value} = decrypt_record(record, secret)
        {{:ok, value}, false}
    end
  end

  defp operate(records, _, secret, %{op: :list_keys, namespace: namespace}) do
    keys =
      records
      |> where([r], r.namespace == ^namespace)
      |> Repo.all()
      |> Enum.map(fn record -> record |> decrypt_record(secret) |> elem(0) end)
      |> Enum.sort()

    {{:ok, keys}, false}
  end

  defp operate(records, credential_id, secret, %{
         op: :put,
         namespace: namespace,
         key: key,
         value: value
       }) do
    {:ok, upsert(records, credential_id, secret, namespace, key, value)}
  end

  defp operate(records, credential_id, secret, %{op: :put_many, records: writes}) do
    changed? =
      writes
      |> Enum.sort_by(fn {{namespace, key}, _value} -> {namespace, key} end)
      |> Enum.reduce(false, fn {{namespace, key}, value}, changed? ->
        upsert(records, credential_id, secret, namespace, key, value) or changed?
      end)

    {:ok, changed?}
  end

  defp operate(records, _, secret, %{op: :delete, namespace: namespace, key: key}) do
    records |> address(namespace, digest_key(secret, namespace, key)) |> delete_records()
  end

  defp operate(records, _, _, %{op: :delete_namespace, namespace: namespace}) do
    records |> where([r], r.namespace == ^namespace) |> delete_records()
  end

  defp operate(records, _, _, %{op: :clear}), do: delete_records(records)

  defp address(records, namespace, digest) do
    where(records, [r], r.namespace == ^namespace and r.key_digest == ^digest)
  end

  defp delete_records(query) do
    {count, _} = Repo.delete_all(query)
    {:ok, count > 0}
  end

  defp upsert(records, credential_id, secret, namespace, key, value) do
    key_digest = digest_key(secret, namespace, key)
    value_digest = digest_value(secret, namespace, key, value)
    payload = Jason.encode!(%{key: key, value: Base.encode64(value)})

    ciphertext =
      case EncryptedString.encrypt(payload) do
        {:ok, encrypted} -> encrypted
        {:error, _} -> Repo.rollback(:storage_unavailable)
      end

    changeset =
      CredentialRecord.changeset(%CredentialRecord{}, %{
        credential_id: credential_id,
        namespace: namespace,
        key_digest: key_digest,
        value_digest: value_digest,
        ciphertext: ciphertext
      })

    conflict =
      from record in CredentialRecord,
        where: record.value_digest != fragment("EXCLUDED.value_digest"),
        update: [
          set: [
            value_digest: fragment("EXCLUDED.value_digest"),
            ciphertext: fragment("EXCLUDED.ciphertext"),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]

    case Repo.insert(changeset,
           conflict_target: [:credential_id, :namespace, :key_digest],
           on_conflict: conflict,
           returning: [:id],
           allow_stale: true
         ) do
      {:ok, %CredentialRecord{id: nil}} ->
        # PostgreSQL holds the conflicting row lock even when the conditional
        # update is skipped. Verify its ciphertext before acknowledging a no-op.
        case Repo.one(address(records, namespace, key_digest)) do
          nil ->
            Repo.rollback(:storage_unavailable)

          record ->
            {^key, ^value} = decrypt_record(record, secret)
            false
        end

      {:ok, %CredentialRecord{}} ->
        true

      {:error, _} ->
        Repo.rollback(:storage_unavailable)
    end
  end

  defp decrypt_record(record, secret) do
    with {:ok, payload} <- SecretConfig.decrypt_strict(record.ciphertext),
         {:ok, %{"key" => key, "value" => encoded}} when is_binary(key) and is_binary(encoded) <-
           Jason.decode(payload),
         {:ok, value} <- Base.decode64(encoded),
         true <- digest_key(secret, record.namespace, key) == record.key_digest,
         true <- digest_value(secret, record.namespace, key, value) == record.value_digest do
      {key, value}
    else
      _ -> Repo.rollback(:corrupt_document)
    end
  end

  defp digest_key(secret, namespace, key),
    do: :crypto.mac(:hmac, :sha256, secret, ["key", digest_address(namespace, key)])

  defp digest_value(secret, namespace, key, value),
    do: :crypto.mac(:hmac, :sha256, secret, ["value", digest_address(namespace, key), value])

  # Explicit length framing keeps persistent digests independent of OTP term encoding.
  defp digest_address(namespace, key),
    do: [<<byte_size(namespace)::32>>, namespace, <<byte_size(key)::32>>, key]
end
