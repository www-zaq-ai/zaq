defmodule Zaq.Engine.Connect.Mutations do
  @moduledoc """
  Atomic canonical Connect configuration and grant mutations for trusted Engine callers.

  Owners are explicit `:org` or `{:person, literal_id}`; these values are not caller
  authentication and must never be sourced directly from browser attributes. All
  operations lock the reloaded credential before the canonical slot, including absent
  slots. Legacy writers do not participate in this protocol.

  Configuration omission retains values. Global `:keep` retains the slot; replacement
  is complete, clears omitted grant material, retains the slot ID and reactivates it.
  Cleanup does not validate auth material or current Person eligibility. Transactions
  compose with outer Repo transactions; secret-free Oban notifications commit with
  writes through `MutationEvents`. No external dispatch occurs in the transaction.
  Management errors are fixed atoms and results contain only allowlisted IDs/status/policy.
  The internal claimed-refresh writer returns a secret-bearing runtime grant only to
  `Connect.Refresh`, whose caller-held locks and snapshot checks precede persistence.

  OAuth attempts may prepare an internal candidate without persisting it. Completion
  still uses the same atomic save and global usability validation below.
  """

  import Ecto.Query
  alias Ecto.Changeset
  alias Zaq.Accounts.Person
  alias Zaq.Channels.Bridge
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.{Credential, Grant, MutationEvents, Snapshot}
  alias Zaq.Engine.Connect.OAuth.Registry, as: OAuthBehaviourRegistry
  alias Zaq.Repo
  alias Zaq.System.AIProviderCredential
  alias Zaq.System.SecretConfig
  alias Zaq.Utils.DateUtils

  @secrets ~w(api_key access_token refresh_token private_key)a
  @config_secrets ~w(api_key private_key client_secret)a
  @auth_config ~w(provider auth_kind request_format scopes issuer key_id client_id client_secret metadata)a
  @config_fields ~w(name provider auth_kind user_level personal_credential_policy secret_binding request_format metadata client_id client_secret scopes issuer private_key key_id api_key expires_at)a
  @no_auth_configuration %{
    personal_credential_policy: :disabled,
    secret_binding: :configuration,
    user_level: false,
    metadata: %{},
    client_id: nil,
    client_secret: nil,
    scopes: [],
    api_key: nil,
    private_key: nil,
    issuer: nil,
    key_id: nil,
    expires_at: nil
  }

  @type owner :: :org | {:person, pos_integer()}
  @type credential_ref :: Credential.t() | integer()
  @type global_instruction :: :keep | :remove | {:replace, map()}
  @type grant_result :: %{
          credential_id: pos_integer(),
          grant_id: pos_integer() | nil,
          status: String.t()
        }
  @type configuration_result :: %{
          credential_id: pos_integer(),
          personal_credential_policy: :disabled | :optional | :required,
          global_grant: grant_result() | nil
        }
  @type error ::
          :cleanup_failed
          | :encryption_failed
          | :global_grant_unusable
          | :incompatible_live_grants
          | :invalid_configuration
          | :invalid_instruction
          | :invalid_material
          | :invalid_owner
          | :mutation_event_enqueue_failed
          | :not_found
  @type result :: {:ok, configuration_result() | grant_result()} | {:error, error()}

  @doc "Atomically saves completed configuration; selecting no-auth clears secrets and the org grant."
  @spec save_credential_configuration(
          credential_ref() | nil,
          map(),
          global_instruction(),
          keyword()
        ) :: result()
  def save_credential_configuration(ref, attrs, global \\ :keep, opts \\ []) do
    transact(fn ->
      attrs = normalize_attrs(attrs, @config_fields, :invalid_configuration)
      validate_instruction(global)
      original = configuration_target(ref, opts)
      {attrs, global} = normalize_no_auth(original, attrs, global)
      candidate = configuration_candidate(original, attrs)

      validate_linked_ai_credential(original, Changeset.apply_changes(candidate))
      validate_auth_change(original, Changeset.apply_changes(candidate), global)

      encrypted_attrs =
        if Map.get(attrs, :auth_kind) == "none",
          do: attrs,
          else: encrypt_attrs(attrs, @config_secrets, opts, :invalid_configuration)

      credential = persist_configuration(original, encrypted_attrs)
      grant = global_grant(credential, global, opts)

      ensure(valid_global_result?(credential, grant, now(opts)), :global_grant_unusable)

      %{
        credential_id: credential.id,
        personal_credential_policy: credential.personal_credential_policy,
        global_grant: if(grant, do: grant_result(grant))
      }
    end)
  end

  @doc """
  Internal trusted admin setup validation. Returns a secret-bearing candidate only to
  OAuthAttempts for encrypted transient storage, never to transports. No write occurs;
  finalization must use `save_credential_configuration/4` with completed global material.
  """
  @spec prepare_oauth_configuration(credential_ref() | nil, map()) ::
          {:ok, Credential.t()} | {:error, atom()}
  def prepare_oauth_configuration(ref, attrs) do
    transact(fn ->
      attrs = normalize_attrs(attrs, @config_fields, :invalid_configuration)
      original = if is_nil(ref), do: %Credential{}, else: lock_credential(ref)
      candidate = original |> configuration_candidate(attrs) |> Changeset.apply_changes()

      ensure(
        candidate.auth_kind == "oauth2" and candidate.secret_binding == :grant,
        :invalid_configuration
      )

      ensure(
        Enum.all?(Map.take(attrs, @config_secrets), fn {_, value} -> present?(value) end),
        :invalid_configuration
      )

      validate_auth_change(original, candidate, {:replace, %{}})
      candidate
    end)
  end

  @doc "Locks and validates a personal OAuth configuration inside the authentication transaction."
  @spec prepare_person_oauth_configuration(pos_integer()) ::
          {:ok, Credential.t()} | {:error, atom()}
  def prepare_person_oauth_configuration(id) do
    in_caller_transaction(fn ->
      credential = lock_credential(id)

      ensure(
        credential.auth_kind == "oauth2" and Credential.personal_grants_enabled?(credential),
        :not_found
      )

      credential
    end)
  end

  @doc "Validates the immutable OAuth configuration binding under the canonical credential lock."
  @spec validate_oauth_configuration(map()) :: {:ok, Credential.t()} | {:error, atom()}
  def validate_oauth_configuration(binding) do
    in_caller_transaction(fn ->
      owner = validate_owner(binding.owner)
      current = if binding.credential_id, do: lock_credential(binding.credential_id)

      ensure(
        binding.config_fingerprint == oauth_configuration_fingerprint(binding.credential_id),
        :invalid_attempt
      )

      credential = oauth_candidate(owner, binding.candidate_config, current)

      ensure(
        credential.provider == binding.provider and credential.auth_kind == "oauth2",
        :invalid_attempt
      )

      if match?({:person, _}, owner),
        do: ensure(Credential.personal_grants_enabled?(credential), :invalid_attempt)

      credential
    end)
  end

  @doc "Configuration revision for OAuth binding, including ciphertext but excluding timestamps."
  @spec oauth_configuration_fingerprint(pos_integer() | nil) :: binary()
  def oauth_configuration_fingerprint(nil), do: :crypto.hash(:sha256, "new-credential")
  def oauth_configuration_fingerprint(id), do: Snapshot.credential(id, timestamps: false)

  defp oauth_candidate({:person, _}, _candidate, current), do: current

  defp oauth_candidate(:org, serialized, _current) do
    case Credential.restore_oauth_configuration(serialized) do
      {:ok, credential} -> credential
      _ -> Repo.rollback(:invalid_attempt)
    end
  end

  defp in_caller_transaction(operation) do
    if Repo.in_transaction?(), do: transact(operation), else: {:error, :transaction_required}
  end

  defp configuration_candidate(original, attrs) do
    candidate = Credential.changeset(original, attrs)
    ensure(candidate.valid?, :invalid_configuration)
    credential = Changeset.apply_changes(candidate)
    validate_metadata(credential)

    if credential.access_scope == "linked_device" do
      ensure(Bridge.linked_device?(credential.provider), :invalid_configuration)
    end

    ensure(
      Enum.all?([:user_level, :scopes], &(not is_nil(Changeset.get_field(candidate, &1)))),
      :invalid_configuration
    )

    candidate
  end

  defp normalize_no_auth(original, attrs, global) do
    if Map.get(attrs, :auth_kind, original.auth_kind) == "none" do
      ensure(global in [:keep, :remove], :invalid_instruction)

      ensure(
        Map.get(attrs, :personal_credential_policy, :disabled) == :disabled and
          Enum.all?(
            [:api_key, :client_id, :client_secret, :private_key],
            &is_nil(Map.get(attrs, &1))
          ),
        :invalid_configuration
      )

      {Map.merge(attrs, @no_auth_configuration), :remove}
    else
      {attrs, global}
    end
  end

  defp validate_linked_ai_credential(%Credential{id: nil}, _candidate), do: :ok

  defp validate_linked_ai_credential(%Credential{id: id}, candidate) do
    case Repo.one(
           from ai in AIProviderCredential,
             where: ai.connect_credential_id == ^id,
             select: ai.provider
         ) do
      nil ->
        :ok

      "openai_codex" ->
        ensure(
          candidate.auth_kind == "oauth2" and candidate.provider == "openai",
          :invalid_configuration
        )

      provider ->
        ensure(
          candidate.auth_kind in ["api_key", "oauth2", "none"] and candidate.provider == provider,
          :invalid_configuration
        )
    end
  end

  @doc "Replaces complete grant material in the credential/owner slot and reactivates it."
  @spec replace_credential_grant(credential_ref(), owner(), map(), keyword()) :: result()
  def replace_credential_grant(ref, owner, material, opts \\ []) do
    transact(fn ->
      credential = lock_credential(ref)
      owner = validate_owner(owner)
      grant = lock_slot(credential.id, owner)
      replace(credential, owner, grant, material, opts) |> grant_result()
    end)
  end

  @doc "Retains a revoked slot while clearing all secret material, even for stale People."
  @spec revoke_credential_grant(credential_ref(), owner()) :: result()
  def revoke_credential_grant(ref, owner), do: cleanup(ref, owner, :revoke)

  @doc "Deletes the slot, restoring absence semantics; repeated removal succeeds."
  @spec remove_credential_grant(credential_ref(), owner()) :: result()
  def remove_credential_grant(ref, owner), do: cleanup(ref, owner, :remove)

  @doc "Internal claimed-refresh writer; caller holds credential/grant locks and verifies its snapshot."
  @spec persist_refreshed_grant(Grant.t(), Credential.t(), map(), keyword()) ::
          {:ok, Grant.t()} | {:error, atom()}
  def persist_refreshed_grant(grant, credential, material, opts) do
    transact(fn ->
      validate_current_person(
        if grant.owner_type == "person", do: {:person, grant.owner_id}, else: :org
      )

      material = normalize_attrs(material, material_fields("oauth2"), :invalid_material)
      validate_grant_metadata(credential, material)
      attrs = Map.put(material, :status, "active")
      changeset = Grant.credential_changeset(grant, credential, attrs)
      ensure(changeset.valid?, :invalid_material)

      ensure(
        usable?(Changeset.apply_changes(changeset), credential, now(opts)),
        :invalid_material
      )

      encrypted =
        encrypt_attrs(material, [:access_token, :refresh_token], opts, :invalid_material)

      changeset =
        Enum.reduce(Map.take(encrypted, [:access_token, :refresh_token]), changeset, fn {key,
                                                                                         value},
                                                                                        acc ->
          Changeset.force_change(acc, key, value)
        end)

      changeset
      |> MutationEvents.persist("grant_tokens_updated")
      |> unwrap(:mutation_event_enqueue_failed)
      |> Repo.reload!()
    end)
  end

  defp transact(fun), do: Repo.transaction(fun)

  defp lock_credential(%Credential{id: id}), do: lock_credential(id)

  defp lock_credential(id) when is_integer(id) do
    Repo.one(from c in Credential, where: c.id == ^id, lock: "FOR UPDATE") ||
      Repo.rollback(:not_found)
  end

  defp lock_credential(_), do: Repo.rollback(:not_found)

  defp validate_owner(:org), do: :org
  defp validate_owner({:person, id} = owner) when is_integer(id) and id > 0, do: owner
  defp validate_owner(_), do: Repo.rollback(:invalid_owner)

  defp lock_slot(id, owner) do
    query =
      from g in Grant,
        where: g.credential_id == ^id and g.resource_type == "connect_credential",
        lock: "FOR UPDATE"

    query =
      case owner do
        :org ->
          where(query, [g], g.owner_type == "org" and is_nil(g.owner_id))

        {:person, person_id} ->
          where(query, [g], g.owner_type == "person" and g.owner_id == ^person_id)
      end

    Repo.one(query)
  end

  defp validate_instruction(:keep), do: :ok
  defp validate_instruction(:remove), do: :ok
  defp validate_instruction({:replace, material}) when is_map(material), do: :ok
  defp validate_instruction(_), do: Repo.rollback(:invalid_instruction)

  defp configuration_target(nil, opts) do
    scope = Keyword.get(opts, :access_scope, "shared")
    ensure(scope in ["shared", "linked_device"], :invalid_configuration)
    %Credential{access_scope: scope}
  end

  defp configuration_target(ref, opts) do
    credential = lock_credential(ref)
    scope = credential.access_scope
    ensure(Keyword.get(opts, :access_scope, scope) == scope, :invalid_configuration)
    credential
  end

  defp persist_configuration(%Credential{id: nil, access_scope: scope}, attrs) do
    unwrap(Connect.create_credential(attrs, access_scope: scope), :invalid_configuration)
  end

  defp persist_configuration(credential, attrs) do
    unwrap(Connect.update_credential(credential, attrs), :invalid_configuration)
  end

  defp global_grant(credential, :keep, _opts), do: lock_slot(credential.id, :org)

  defp global_grant(credential, :remove, _opts) do
    case lock_slot(credential.id, :org) do
      nil ->
        nil

      grant ->
        unwrap(MutationEvents.delete(grant), :cleanup_failed)
        nil
    end
  end

  defp global_grant(credential, {:replace, material}, opts) do
    grant = lock_slot(credential.id, :org)

    if opts[:require_active] do
      ensure(usable?(grant, credential, now(opts)), :global_grant_unusable)
    end

    replace(credential, :org, grant, material, opts)
  end

  defp validate_auth_change(%Credential{id: nil}, _candidate, _global), do: :ok

  defp validate_auth_change(original, candidate, global) do
    if Map.take(original, @auth_config) != Map.take(candidate, @auth_config) do
      query =
        from g in Grant,
          where:
            g.credential_id == ^original.id and g.resource_type == "connect_credential" and
              g.status == "active",
          order_by: g.id,
          lock: "FOR UPDATE"

      incompatible =
        Enum.any?(Repo.all(query), fn grant ->
          not (grant.owner_type == "org" and replaces_or_removes_global?(global))
        end)

      ensure(not incompatible, :incompatible_live_grants)
    end
  end

  defp replaces_or_removes_global?(:remove), do: true
  defp replaces_or_removes_global?({:replace, _}), do: true
  defp replaces_or_removes_global?(_), do: false

  defp replace(credential, owner, grant, material, opts) do
    validate_current_person(owner)
    fields = material_fields(credential.auth_kind)
    material = normalize_attrs(material, fields, :invalid_material)
    validate_grant_metadata(credential, material)

    ensure(
      Enum.all?(Map.take(material, @secrets), fn {_, value} -> present?(value) end),
      :invalid_material
    )

    owner_attrs =
      case owner do
        :org -> %{owner_type: "org", owner_id: nil}
        {:person, id} -> %{owner_type: "person", owner_id: id}
      end

    attrs =
      @secrets
      |> Map.new(&{&1, nil})
      |> Map.merge(%{expires_at: nil, metadata: %{}, status: "active"})
      |> Map.merge(material)
      |> Map.merge(owner_attrs)

    changeset = Grant.credential_changeset(grant || %Grant{}, credential, attrs)
    ensure(changeset.valid?, :invalid_material)
    ensure(usable?(Changeset.apply_changes(changeset), credential, now(opts)), :invalid_material)
    encrypted = encrypt_attrs(material, @secrets, opts, :invalid_material)
    changeset = force_secret_changes(changeset, encrypted)

    changeset
    |> MutationEvents.persist("grant_replaced")
    |> unwrap(:invalid_material)
    |> Repo.reload!()
  end

  defp material_fields("api_key"), do: [:api_key, :expires_at]
  defp material_fields("oauth2"), do: [:access_token, :refresh_token, :expires_at, :metadata]
  defp material_fields("jwt_bearer"), do: [:private_key, :expires_at]

  defp material_fields("none"), do: []

  defp validate_grant_metadata(%Credential{auth_kind: "oauth2"} = credential, material) do
    metadata = Map.get(material, :metadata, %{})
    profile = Zaq.Utils.Map.read_any(credential.metadata || %{}, ["auth_profile", :auth_profile])

    case OAuthBehaviourRegistry.fetch(profile) do
      {:ok, behaviour} -> ensure(behaviour.valid_grant_metadata?(metadata), :invalid_material)
      {:error, _} -> Repo.rollback(:invalid_configuration)
    end
  end

  defp validate_grant_metadata(_credential, _material), do: :ok

  defp validate_current_person(:org), do: :ok

  defp validate_current_person({:person, id}) do
    ensure(
      Repo.exists?(from p in Person, where: p.id == ^id and p.status == "active"),
      :person_unavailable
    )
  end

  defp cleanup(ref, owner, action) do
    transact(fn ->
      credential = lock_credential(ref)
      grant = lock_slot(credential.id, validate_owner(owner))
      result = cleanup_slot(credential.id, grant, action)

      if action == :remove and owner == :org and credential.access_scope == "linked_device" do
        ensure(
          not Repo.exists?(from g in Grant, where: g.credential_id == ^credential.id),
          :cleanup_failed
        )

        unwrap(MutationEvents.delete(credential), :cleanup_failed)
      end

      result
    end)
  end

  defp cleanup_slot(id, nil, _), do: %{credential_id: id, grant_id: nil, status: "absent"}

  defp cleanup_slot(id, grant, :remove) do
    unwrap(MutationEvents.delete(grant), :cleanup_failed)
    %{credential_id: id, grant_id: grant.id, status: "absent"}
  end

  defp cleanup_slot(_id, grant, :revoke) do
    attrs =
      @secrets
      |> Map.new(&{&1, nil})
      |> Map.merge(%{status: "revoked", expires_at: nil, metadata: %{}})

    grant
    |> Changeset.change(attrs)
    |> force_secret_changes(%{})
    |> MutationEvents.persist("grant_revoked")
    |> unwrap(:cleanup_failed)
    |> grant_result()
  end

  # Unreadable ciphertext loads as nil, so ordinary changeset diffing cannot prove
  # erasure. Force every secret column, including omitted replacement material.
  defp force_secret_changes(changeset, values) do
    Enum.reduce(@secrets, changeset, fn field, acc ->
      Changeset.force_change(acc, field, Map.get(values, field))
    end)
  end

  defp usable?(nil, _, _), do: false

  defp usable?(grant, credential, now) do
    grant.status == "active" and Grant.compatible_configuration?(grant, credential) and
      (is_nil(grant.expires_at) or DateTime.compare(grant.expires_at, now) == :gt) and
      required_material?(grant)
  end

  defp required_material?(%Grant{auth_kind: "api_key"} = grant), do: present?(grant.api_key)
  defp required_material?(%Grant{auth_kind: "oauth2"} = grant), do: present?(grant.access_token)

  defp required_material?(%Grant{auth_kind: "jwt_bearer"} = grant),
    do:
      Enum.all?([grant.issuer, grant.key_id], &present?/1) and
        Grant.private_key?(grant.private_key)

  defp required_material?(_), do: false

  defp valid_global_result?(%Credential{auth_kind: "none"}, nil, _now), do: true

  defp valid_global_result?(%Credential{personal_credential_policy: :required}, _grant, _now),
    do: true

  defp valid_global_result?(credential, grant, now), do: usable?(grant, credential, now)

  defp present?(value) when is_binary(value),
    do: String.valid?(value) and String.trim(value) not in ["", "••••••••"]

  defp present?(_), do: false

  defp normalize_attrs(attrs, allowed, error) when is_map(attrs) and not is_struct(attrs) do
    Enum.reduce(attrs, %{}, fn {key, value}, acc ->
      field = Enum.find(allowed, &(key == &1 or key == Atom.to_string(&1)))
      ensure(not is_nil(field) and not Map.has_key?(acc, field), error)
      Map.put(acc, field, value)
    end)
  end

  defp normalize_attrs(_, _, error), do: Repo.rollback(error)

  defp validate_metadata(%{auth_kind: "oauth2", metadata: metadata}) do
    allowed = [:authorize_url, :token_url, :auth_profile, :pkce, :authorize_params]
    normalized = normalize_attrs(metadata, allowed, :invalid_configuration)

    Enum.each(normalized, fn
      {:pkce, value} ->
        ensure(is_boolean(value), :invalid_configuration)

      {:authorize_params, value} ->
        params =
          normalize_attrs(
            value,
            [:prompt, :access_type, :include_granted_scopes, :login_hint, :audience],
            :invalid_configuration
          )

        ensure(Enum.all?(params, fn {_, v} -> present?(v) end), :invalid_configuration)

      {_, value} ->
        ensure(present?(value), :invalid_configuration)
    end)
  end

  defp validate_metadata(%{metadata: metadata}) do
    normalized = normalize_attrs(metadata, [:auth_profile_id, :subject], :invalid_configuration)
    ensure(Enum.all?(normalized, fn {_, value} -> present?(value) end), :invalid_configuration)
  end

  defp encrypt_attrs(attrs, fields, opts, error) do
    Enum.reduce(Map.take(attrs, fields), attrs, fn {field, value}, acc ->
      ensure(present?(value), error)

      case SecretConfig.encrypt(value, opts) do
        {:ok, ciphertext} -> Map.put(acc, field, ciphertext)
        {:error, _} -> Repo.rollback(:encryption_failed)
      end
    end)
  end

  defp now(opts), do: DateUtils.now(opts)

  defp grant_result(grant),
    do: %{credential_id: grant.credential_id, grant_id: grant.id, status: grant.status}

  defp ensure(true, _), do: :ok
  defp ensure(false, error), do: Repo.rollback(error)
  defp unwrap({:ok, value}, _), do: value
  defp unwrap({:error, _}, error), do: Repo.rollback(error)
end
