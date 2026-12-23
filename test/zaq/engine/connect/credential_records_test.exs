defmodule Zaq.Engine.Connect.CredentialRecordsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import Zaq.CredentialDocumentFixtures, only: [credential_document_fixture: 0, document: 3]

  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.Grant
  alias Zaq.WhatsAppFixtures

  setup do
    %{binding: credential_document_fixture()}
  end

  property "durable record keys and binary values round-trip and are isolated by namespace", %{
    binding: binding
  } do
    check all(
            key <- string(:alphanumeric, min_length: 1, max_length: 50),
            value <- binary(max_length: 1024),
            max_runs: 20
          ) do
      assert :ok = document(binding, :put, %{namespace: "creds", key: key, value: value})
      assert {:ok, ^value} = document(binding, :get, %{namespace: "creds", key: key})
      assert :error = document(binding, :get, %{namespace: "tctoken", key: key})
    end
  end

  test "each record has its own encrypted payload and protected key, and batches stay atomic", %{
    binding: binding
  } do
    records = %{
      {"creds", "private-key-one"} => "private-value-one",
      {"creds", "private-key-two"} => "private-value-two"
    }

    before = Repo.aggregate(Oban.Job, :count)

    assert :ok = document(binding, :put_many, %{records: records})
    assert Repo.aggregate(Oban.Job, :count) == before + 1
    assert :ok = document(binding, :put_many, %{records: records})
    assert Repo.aggregate(Oban.Job, :count) == before + 1

    %{rows: rows} =
      Repo.query!(
        "SELECT namespace, key_digest, ciphertext FROM connect_credential_records WHERE credential_id = $1",
        [binding.credential_id]
      )

    assert length(rows) == 2

    for ["creds", digest, ciphertext] <- rows do
      assert byte_size(digest) == 32
      assert String.starts_with?(ciphertext, "enc:")
      refute ciphertext =~ "private-"
      refute digest =~ "private-"
    end

    assert {:ok, ["private-key-one", "private-key-two"]} =
             document(binding, :list_keys, %{namespace: "creds"})

    assert {:error, :rollback} =
             Repo.transaction(fn ->
               assert :ok =
                        document(binding, :put_many, %{
                          records: %{
                            {"creds", "private-key-one"} => "new",
                            {"other", "another"} => "new"
                          }
                        })

               Repo.rollback(:rollback)
             end)

    assert {:ok, "private-value-one"} =
             document(binding, :get, %{namespace: "creds", key: "private-key-one"})

    assert :error = document(binding, :get, %{namespace: "other", key: "another"})

    assert :ok =
             document(binding, :put, %{
               namespace: "creds",
               key: "private-key-one",
               value: "updated"
             })

    assert {:ok, "updated"} =
             document(binding, :get, %{namespace: "creds", key: "private-key-one"})

    assert {:ok, "private-value-two"} =
             document(binding, :get, %{namespace: "creds", key: "private-key-two"})
  end

  test "individual limits, no-op writes and valid grant expiry remain independent", %{
    binding: binding
  } do
    grant = Repo.get_by!(Grant, credential_id: binding.credential_id)
    expires = DateTime.add(DateTime.utc_now(:second), 3600)
    grant = Repo.update!(Ecto.Changeset.change(grant, expires_at: expires))

    assert :ok = document(binding, :put, %{namespace: "a", key: "old", value: "original"})
    count = Repo.aggregate(Oban.Job, :count)
    assert :ok = document(binding, :put, %{namespace: "a", key: "old", value: "original"})
    assert :ok = document(binding, :delete, %{namespace: "a", key: "absent"})
    assert Repo.aggregate(Oban.Job, :count) == count

    oversized = :binary.copy("x", 1_048_577)

    assert {:error, :invalid_request} =
             document(binding, :put_many, %{
               records: %{
                 {"a", "old"} => "new",
                 {"a", "too-large"} => oversized
               }
             })

    assert {:ok, "original"} = document(binding, :get, %{namespace: "a", key: "old"})
    assert :error = document(binding, :get, %{namespace: "a", key: "too-large"})
    assert Repo.get!(Grant, grant.id) == grant
  end

  test "corrupt ciphertext fails closed and does not affect another record", %{binding: binding} do
    assert :ok = document(binding, :put, %{namespace: "a", key: "key", value: "first"})
    assert :ok = document(binding, :put, %{namespace: "b", key: "key", value: "second"})

    Repo.query!(
      "UPDATE connect_credential_records SET ciphertext = 'enc:invalid' WHERE credential_id = $1 AND namespace = 'a'",
      [binding.credential_id]
    )

    assert {:error, :corrupt_document} = document(binding, :get, %{namespace: "a", key: "key"})
    assert {:error, :corrupt_document} = document(binding, :list_keys, %{namespace: "a"})
    assert {:ok, "second"} = document(binding, :get, %{namespace: "b", key: "key"})
  end

  test "other providers retain version one aggregate documents and do not write record rows" do
    config = WhatsAppFixtures.connector(%{provider: "telegram"})

    assert {:ok, binding} =
             Connect.credential_document(%{op: :bind, channel_config_id: config.id})

    assert :ok = document(binding, :put, %{namespace: "creds", key: "self", value: "retained"})
    assert {:ok, "retained"} = document(binding, :get, %{namespace: "creds", key: "self"})

    grant = Repo.get_by!(Grant, credential_id: binding.credential_id)

    assert %{"version" => 1, "records" => %{"creds" => %{"self" => encoded}}} =
             Jason.decode!(grant.api_key)

    assert Base.decode64!(encoded) == "retained"

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM connect_credential_records WHERE credential_id = $1",
               [binding.credential_id]
             )
  end

  test "legacy WhatsApp grants require an explicit fresh binding and are never rewritten" do
    config = WhatsAppFixtures.connector()
    original = ~s({"version":1,"records":{"creds":{"self":"cHJpdmF0ZQ=="}}})

    assert {:ok, saved} =
             Connect.save_credential_configuration(
               nil,
               %{
                 name: "Legacy connector document #{config.id}",
                 provider: "whatsapp",
                 auth_kind: "api_key",
                 secret_binding: :grant,
                 personal_credential_policy: :disabled,
                 metadata: %{
                   "auth_profile_id" => "credential_document_v1",
                   "subject" => "channel_config:#{config.id}"
                 }
               },
               {:replace, %{api_key: original}}
             )

    config
    |> Ecto.Changeset.change(
      settings: Map.put(config.settings, "credential_document_id", saved.credential_id)
    )
    |> Repo.update!()

    assert {:error, :invalid_binding} =
             Connect.credential_document(%{op: :bind, channel_config_id: config.id})

    assert Repo.get_by!(Grant, credential_id: saved.credential_id).api_key == original

    binding = credential_document_fixture()
    assert :ok = document(binding, :put, %{namespace: "creds", key: "self", value: "fresh"})
    assert {:ok, "fresh"} = document(binding, :get, %{namespace: "creds", key: "self"})
    assert Repo.get_by!(Grant, credential_id: saved.credential_id).api_key == original
  end

  test "binding an existing connector revalidates its provider and canonical grant", %{
    binding: binding
  } do
    request = %{
      op: :bind,
      channel_config_id: binding.channel_config_id,
      expected_provider: "whatsapp"
    }

    assert {:ok, ^binding} = Connect.credential_document(request)

    assert {:error, :invalid_provider} =
             Connect.credential_document(%{request | expected_provider: "telegram"})

    assert {:ok, _} = Connect.revoke_credential_grant(binding.credential_id, :org)
    assert {:error, :credential_revoked} = Connect.credential_document(request)

    assert {:ok, _} = Connect.remove_credential_grant(binding.credential_id, :org)
    assert {:error, :global_credential_missing} = Connect.credential_document(request)
  end

  test "revoked, missing and expired grants cannot access or mutate row records", %{
    binding: binding
  } do
    assert :ok = document(binding, :put, %{namespace: "a", key: "key", value: "first"})
    grant = Repo.get_by!(Grant, credential_id: binding.credential_id)
    expired = DateTime.add(DateTime.utc_now(:second), -1)
    Repo.update!(Ecto.Changeset.change(grant, expires_at: expired))

    assert {:error, :credential_expired} = document(binding, :get, %{namespace: "a", key: "key"})
    assert {:error, :credential_expired} = document(binding, :clear, %{})
    assert {:ok, _} = Connect.revoke_credential_grant(binding.credential_id, :org)

    assert {:error, :credential_revoked} =
             document(binding, :put, %{namespace: "a", key: "key", value: "lost"})

    assert {:ok, _} = Connect.remove_credential_grant(binding.credential_id, :org)
    assert {:error, :global_credential_missing} = document(binding, :clear, %{})
  end
end
