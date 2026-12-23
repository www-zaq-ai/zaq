defmodule Zaq.Engine.Connect.CredentialRecord do
  @moduledoc """
  An independently encrypted protocol record owned by one connector credential.

  The key digest identifies the record without storing its original address in
  plaintext. The ciphertext contains both the original key and value.
  """

  use Ecto.Schema
  import Ecto.Changeset

  schema "connect_credential_records" do
    belongs_to :credential, Zaq.Engine.Connect.Credential
    field :namespace, :string
    field :key_digest, :binary, redact: true
    field :value_digest, :binary, redact: true
    field :ciphertext, :string, redact: true

    timestamps(type: :utc_datetime)
  end

  @doc false
  @spec changeset(%__MODULE__{}, map()) :: Ecto.Changeset.t()
  def changeset(record, attrs) do
    record
    |> change(attrs)
    |> validate_required([:credential_id, :namespace, :key_digest, :value_digest, :ciphertext])
  end
end
