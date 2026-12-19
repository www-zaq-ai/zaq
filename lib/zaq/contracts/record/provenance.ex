defmodule Zaq.Contracts.Record.Provenance do
  @moduledoc """
  Authenticated provenance for data-source Records.

  Provenance proves that a Record and its permission projection were issued by
  ZAQ. It is not an authorization grant; callers must still use their trusted
  actor context for permission decisions.

  Version 2 additionally binds source scope, direct parents/revision and the
  opaque materialization handle. `verify_source/2` returns only complete source
  facts, never policy values or permission grants. These facts attest an issuance
  snapshot; source owners must verify their current revision before policy use.
  Version 1 remains verifiable as legacy evidence but always requires source
  refresh before policy resolution. Neither verification path dispatches.
  Display fields such as name, MIME type and URL are not authorization evidence.
  """

  alias Plug.Crypto.{KeyGenerator, MessageVerifier}
  alias Zaq.Contracts.Record
  alias Zaq.Helpers

  @salt "zaq.record.provenance"
  @version 2
  @supported_versions [1, @version]
  @max_config_id 9_223_372_036_854_775_807
  @payload_keys MapSet.new(["v", "claims"])
  @record_claim_keys [
    "record_id",
    "provider_record_id",
    "kind",
    "parent_id",
    "parent_ids",
    "permissions"
  ]

  @type claims :: map()

  @spec issue(Record.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def issue(record, claims \\ %{}, opts \\ [])

  def issue(%Record{} = record, claims, opts) when is_map(claims) do
    payload = %{"v" => @version, "claims" => canonical_claims(record, claims)}
    sign_payload(payload, opts)
  end

  def issue(_record, _claims, _opts), do: {:error, :invalid_record_provenance}

  @spec seal(Record.t(), map(), keyword()) :: {:ok, Record.t()} | {:error, term()}
  def seal(%Record{} = record, claims \\ %{}, opts \\ []) do
    with {:ok, ref} <- issue(%{record | provenance_ref: nil}, claims, opts) do
      {:ok, %{record | provenance_ref: ref}}
    end
  end

  @spec verify(Record.t(), keyword()) :: {:ok, claims()} | {:error, term()}
  def verify(record, opts \\ []) do
    with {:ok, _version, claims} <- verified_claims(record, opts) do
      {:ok, claims}
    end
  end

  @doc """
  Verifies complete v2 source facts without disclosing other issuer claims.

  Legacy or incomplete source snapshots require a trusted owner refresh. A signed
  revision is not proof of current ancestry or existence, and copied policy levels
  never participate in this result. Source visibility remains the caller's concern.
  """
  @spec verify_source(Record.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_source(record, opts \\ []) do
    with {:ok, version, claims} <- verified_claims(record, opts) do
      verify_source_claims(record, version, claims)
    end
  end

  @doc "Returns signed claims from a reference with a valid signed parent set."
  @spec verify_ref(String.t(), keyword()) :: {:ok, claims()} | {:error, term()}
  def verify_ref(ref, opts \\ [])

  def verify_ref(ref, opts) when is_binary(ref) do
    with {:ok, _version, claims} <- decode_ref(ref, opts),
         :ok <- validate_signed_parents(claims) do
      {:ok, claims}
    end
  end

  def verify_ref(_ref, _opts), do: {:error, :invalid_record_provenance}

  @doc "Removes the runtime download capability from a verified reference before persistence."
  @spec without_materialization_handle(String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def without_materialization_handle(ref, opts \\ [])

  def without_materialization_handle(ref, opts) when is_binary(ref) do
    case decode_ref(ref, opts) do
      {:ok, @version, %{"source" => %{"materialization_handle" => handle}} = claims}
      when is_binary(handle) ->
        claims = put_in(claims, ["source", "materialization_handle"], nil)
        sign_payload(%{"v" => @version, "claims" => claims}, opts)

      {:ok, _version, _claims} ->
        {:ok, ref}

      {:error, _reason} = error ->
        error
    end
  end

  def without_materialization_handle(_ref, _opts), do: {:error, :invalid_record_provenance}

  defp verified_claims(%Record{provenance_ref: ref} = record, opts) when is_binary(ref) do
    with {:ok, version, claims} <- decode_ref(ref, opts),
         :ok <- verify_claims(record, version, claims) do
      {:ok, version, claims}
    end
  end

  defp verified_claims(%Record{}, _opts), do: {:error, :missing_record_provenance}
  defp verified_claims(_record, _opts), do: {:error, :invalid_record_provenance}

  @doc "Projects the current canonical Record and source bindings for trusted issuance."
  @spec canonical_claims(Record.t(), map()) :: map()
  def canonical_claims(%Record{} = record, claims \\ %{}) when is_map(claims) do
    canonical = claims |> json_safe_map() |> Map.merge(record_claims(record))

    scope =
      %{
        "provider" => source_attribute(record, :provider, canonical),
        "config_id" => source_attribute(record, :config_id, canonical)
      }
      |> reject_nil_values()
      |> json_safe_map()

    canonical
    |> Map.drop(["provider", "config_id"])
    |> Map.merge(scope)
    |> Map.update("parent_ids", nil, &source_parent_ids/1)
    |> Map.put("source", source_claims(record, scope))
  end

  @spec permission_projection(nil | [Record.t() | map()]) :: map()
  def permission_projection(nil), do: %{"state" => "not_loaded", "entries" => nil}

  def permission_projection(permissions) when is_list(permissions) do
    entries =
      permissions
      |> Enum.map(&permission_entry/1)
      |> Enum.sort_by(&Jason.encode!/1)

    %{"state" => "loaded", "entries" => entries}
  end

  def permission_projection(_permissions), do: %{"state" => "invalid", "entries" => nil}

  defp verify_signature(ref, opts) do
    case MessageVerifier.verify(ref, secret(opts)) do
      {:ok, encoded} -> {:ok, encoded}
      :error -> {:error, :invalid_record_provenance}
    end
  end

  defp sign_payload(payload, opts) do
    case Jason.encode(payload) do
      {:ok, encoded} -> {:ok, MessageVerifier.sign(encoded, secret(opts))}
      {:error, _reason} -> {:error, :invalid_record_provenance}
    end
  end

  defp decode_ref(ref, opts) do
    with {:ok, encoded} <- verify_signature(ref, opts),
         {:ok, payload} <- Jason.decode(encoded) do
      validate_payload(payload)
    end
  end

  defp validate_payload(%{"v" => version, "claims" => claims} = payload)
       when version in @supported_versions and is_map(claims) do
    with :ok <- validate_payload_keys(payload) do
      {:ok, version, claims}
    end
  end

  defp validate_payload(%{"v" => _version}), do: {:error, :unsupported_record_provenance}
  defp validate_payload(_payload), do: {:error, :invalid_record_provenance}

  defp validate_signed_parents(%{"parent_ids" => parents}) when is_list(parents) do
    if Enum.all?(parents, &(is_binary(&1) and &1 != "")),
      do: :ok,
      else: {:error, :invalid_record_provenance}
  end

  defp validate_signed_parents(_claims), do: {:error, :invalid_record_provenance}

  defp validate_payload_keys(payload) do
    keys = payload |> Map.keys() |> MapSet.new()

    if MapSet.equal?(keys, @payload_keys) do
      :ok
    else
      {:error, :invalid_record_provenance}
    end
  end

  defp verify_claims(%Record{} = record, version, claims) do
    expected = expected_claims(record, version, claims)

    if claims == expected do
      :ok
    else
      {:error, :record_provenance_mismatch}
    end
  end

  defp expected_claims(record, 1, claims) do
    record_claims =
      if Map.has_key?(claims, "parent_ids"),
        do: record_claims(record),
        else: Map.delete(record_claims(record), "parent_ids")

    claims
    |> Map.drop(record_claim_keys())
    |> json_safe_map()
    |> Map.merge(record_claims)
  end

  defp expected_claims(record, @version, claims) do
    canonical_claims(record, Map.drop(claims, ["source" | record_claim_keys()]))
  end

  defp source_claims(record, scope) do
    %{
      "provider" => scope["provider"],
      "config_id" => source_config_id(scope["config_id"]),
      "provider_record_id" => provider_record_id(record),
      "kind" => json_safe_value(record.kind),
      "parent_ids" => source_parent_ids(record.parent_ids),
      "parent_revision" => source_attribute(record, :parent_revision, %{}),
      "materialization_handle" => record.materialization_handle
    }
  end

  defp source_attribute(record, :config_id, claims) do
    attrs = record.attributes || %{}
    value = Map.get(attrs, "config_id", Map.get(attrs, :config_id, Map.get(claims, "config_id")))
    issued = Map.get(claims, "config_id")

    if is_integer(issued) and value == to_string(issued), do: issued, else: value
  end

  defp source_attribute(record, key, claims) do
    attrs = record.attributes || %{}
    string_key = Atom.to_string(key)
    Map.get(attrs, string_key, Map.get(attrs, key, Map.get(claims, string_key)))
  end

  defp source_config_id(id) when is_integer(id), do: Integer.to_string(id)
  defp source_config_id(id), do: id

  defp source_parent_ids(ids) when is_list(ids), do: ids |> Enum.uniq() |> Enum.sort()
  defp source_parent_ids(ids), do: ids

  defp verify_source_claims(_record, 1, _claims), do: {:error, :source_refresh_required}

  defp verify_source_claims(record, @version, %{"source" => source}) do
    cond do
      Enum.any?(~w(provider config_id parent_revision), &is_nil(source[&1])) ->
        {:error, :source_refresh_required}

      valid_source_identity?(source) and valid_source_parents?(record, source) ->
        {:ok, source}

      true ->
        {:error, :invalid_source_provenance}
    end
  end

  defp valid_source_identity?(source) do
    nonempty_string?(source["provider"]) and valid_source_config_id?(source["config_id"]) and
      nonempty_string?(source["provider_record_id"]) and
      source["kind"] in ["file", "folder", "spreadsheet"] and
      nonempty_string?(source["parent_revision"]) and
      (is_nil(source["materialization_handle"]) or
         nonempty_string?(source["materialization_handle"]))
  end

  defp valid_source_parents?(record, %{"parent_ids" => parents}) do
    is_list(parents) and Enum.all?(parents, &nonempty_string?/1) and
      (is_nil(record.parent_id) or record.parent_id in parents)
  end

  defp valid_source_config_id?(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {integer, ""} when integer > 0 and integer <= @max_config_id ->
        Integer.to_string(integer) == id

      _ ->
        false
    end
  end

  defp valid_source_config_id?(_id), do: false

  defp nonempty_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp record_claims(%Record{} = record) do
    %{
      "record_id" => json_safe_value(record.id),
      "provider_record_id" => provider_record_id(record),
      "kind" => json_safe_value(record.kind),
      "parent_id" => json_safe_value(record.parent_id),
      "parent_ids" => record.parent_ids,
      "permissions" => permission_projection(record.permissions)
    }
    |> reject_nil_values()
  end

  defp record_claim_keys, do: @record_claim_keys

  defp permission_entry(%Record{} = permission) do
    attrs = permission.attributes || %{}

    %{
      "permission_id" => first_present([permission.id, attr(attrs, "permission_id")]),
      "principal" => principal(attrs),
      "role" => first_present([attr(attrs, "role"), attr(attrs, "access_role")]),
      "rights" => rights(attrs),
      "inherited" => boolean_value(attr(attrs, "inherited") || attr(attrs, "inherited?")),
      "origin_resource_id" => attr(attrs, "origin_resource_id")
    }
    |> reject_nil_values()
  end

  defp permission_entry(%{} = permission) do
    permission
    |> record_from_permission_map()
    |> permission_entry()
  end

  defp permission_entry(other) do
    %{"invalid" => json_safe_value(other)}
  end

  defp provider_record_id(%Record{} = record) do
    first_present([
      attr(record.attributes || %{}, "provider_record_id"),
      record.id
    ])
  end

  defp record_from_permission_map(map) do
    %Record{
      id: string_key(map, "id"),
      kind: string_key(map, "kind") || :permission,
      name: string_key(map, "name"),
      permissions: string_key(map, "permissions"),
      attributes: string_key(map, "attributes") || %{}
    }
  end

  defp principal(attrs) do
    type = first_present([attr(attrs, "principal_type"), attr(attrs, "type")])

    key =
      first_present([
        attr(attrs, "principal_key"),
        attr(attrs, "principal_id"),
        attr(attrs, "target_id"),
        attr(attrs, "email"),
        attr(attrs, "emailAddress"),
        attr(attrs, "email_address"),
        attr(attrs, "domain")
      ])

    %{"type" => json_safe_value(type), "key" => normalize_principal_key(key)}
    |> reject_nil_values()
  end

  defp normalize_principal_key(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalize_principal_key(value), do: json_safe_value(value)

  defp rights(attrs) do
    attrs
    |> attr("access_rights")
    |> List.wrap()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&json_safe_value/1)
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&Helpers.blank?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp attr(map, key) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> Map.get(map, key)
  end

  defp string_key(map, key) do
    Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
  end

  defp first_present(values),
    do: Enum.find(values, &(not is_nil(&1) and &1 != "")) |> json_safe_value()

  defp boolean_value(nil), do: nil
  defp boolean_value(value) when is_boolean(value), do: value
  defp boolean_value("true"), do: true
  defp boolean_value("false"), do: false
  defp boolean_value(value), do: json_safe_value(value)

  defp json_safe_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), json_safe_value(value)} end)
    |> Map.new()
  end

  defp json_safe_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp json_safe_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp json_safe_value(%Date{} = value), do: Date.to_iso8601(value)
  defp json_safe_value(%Time{} = value), do: Time.to_iso8601(value)
  defp json_safe_value(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe_value(value) when is_map(value), do: json_safe_map(value)
  defp json_safe_value(value) when is_list(value), do: Enum.map(value, &json_safe_value/1)
  defp json_safe_value(value), do: value

  defp reject_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp secret(opts) do
    key_base = Keyword.get(opts, :secret_key_base) || ZaqWeb.Endpoint.config(:secret_key_base)
    KeyGenerator.generate(key_base, @salt)
  end
end
