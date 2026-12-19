defmodule Zaq.Contracts.Record do
  @moduledoc """
  Canonical domain-agnostic record payload.

  A pure struct — it never dispatches. A record may travel between nodes
  **unmaterialized**: full metadata with `content: nil` and a signed
  `materialization_handle` that can be redeemed by `Zaq.Materialization`.
  """

  alias Zaq.Materialization.Handle

  # What may leave the struct as JSON. `raw` is deliberately absent because it holds
  # provider internals. Signed handles/tokens are JSON-safe.
  @public_fields [
    :id,
    :kind,
    :content,
    :name,
    :parent_id,
    :mime_type,
    :path,
    :url,
    :size,
    :description,
    :icon,
    :created_at,
    :modified_at,
    :change_type,
    :lifecycle_state,
    :deleted_at,
    :permissions,
    :parent_ids,
    :owners,
    :attributes,
    :materialization_handle,
    :provenance_ref
  ]

  @derive {Jason.Encoder, only: @public_fields}

  @enforce_keys [:id, :kind]
  @semantic_type :record
  defstruct [
    :id,
    :kind,
    :content,
    :name,
    :parent_id,
    :mime_type,
    :path,
    :url,
    :size,
    :description,
    :icon,
    :created_at,
    :modified_at,
    :change_type,
    :lifecycle_state,
    :deleted_at,
    :permissions,
    :materialization_handle,
    :provenance_ref,
    parent_ids: [],
    owners: [],
    attributes: %{},
    raw: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          kind: :file | :folder | :permission | :spreadsheet | atom(),
          content: String.t() | [term()] | map() | nil,
          name: String.t() | nil,
          parent_id: String.t() | nil,
          parent_ids: [String.t()],
          mime_type: String.t() | nil,
          path: String.t() | nil,
          url: String.t() | nil,
          size: integer() | nil,
          description: String.t() | nil,
          owners: [map()],
          icon: map() | String.t() | nil,
          created_at: DateTime.t() | nil,
          modified_at: DateTime.t() | nil,
          change_type: :created | :updated | :deleted | nil,
          lifecycle_state: :active | :deleted | nil,
          deleted_at: DateTime.t() | nil,
          permissions: nil | [t()],
          attributes: map(),
          raw: map(),
          materialization_handle: String.t() | nil,
          provenance_ref: String.t() | nil
        }

  @doc """
  Returns the semantic Zoi type for canonical records.

  The JSON Schema representation is intentionally permissive because records can
  carry arbitrary provider payloads, while runtime validation still requires the
  canonical `%#{inspect(__MODULE__)}{}` struct.

  With `verify_provenance: false`, `allow_handle_only: true` also accepts a
  serialized lazy file with a valid materialization handle and no provenance
  reference. This verifies the handle, not the file metadata or read access.
  """
  @spec zoi_type(keyword()) :: Zoi.schema()
  def zoi_type(opts \\ []) do
    {verify_provenance?, opts} = Keyword.pop(opts, :verify_provenance, true)
    {allow_handle_only?, opts} = Keyword.pop(opts, :allow_handle_only, false)

    validator =
      if verify_provenance?,
        do: :validate_zoi_type,
        else: :validate_zoi_record_struct

    metadata =
      opts
      |> Keyword.get(:metadata, [])
      |> Keyword.put(:zaq_semantic_type, @semantic_type)

    schema =
      if verify_provenance? do
        Zoi.object(
          zoi_fields(),
          opts
          |> Keyword.put(:metadata, metadata)
          |> Keyword.put(:unrecognized_keys, :preserve)
          |> Keyword.put(:coerce, true)
        )
      else
        opts
        |> Keyword.put(:metadata, metadata)
        |> Zoi.any()
      end

    schema
    |> Zoi.transform(
      {__MODULE__, :zoi_record_from_map, [not verify_provenance? and allow_handle_only?]}
    )
    |> Zoi.refine({__MODULE__, validator, []})
  end

  defp zoi_fields do
    %{
      id: Zoi.string(description: "Canonical record id."),
      kind: Zoi.string(description: "Canonical record kind.", coerce: true),
      parent_id:
        Zoi.string(description: "Canonical parent id; null for a root record.") |> Zoi.nullable(),
      parent_ids:
        Zoi.list(Zoi.string(),
          description: "Direct parents bound by provenance v2; copy unchanged when present."
        )
        |> Zoi.nullable()
        |> Zoi.optional(),
      permissions:
        Zoi.list(Zoi.any(), description: "Permission projection covered by provenance.")
        |> Zoi.nullable(),
      attributes:
        Zoi.object(
          %{
            provider_record_id:
              Zoi.string(description: "Provider identity covered by provenance.")
              |> Zoi.optional(),
            parent_revision:
              Zoi.any(
                description: "Opaque source-owner parent revision; copy unchanged when present."
              )
              |> Zoi.optional()
          },
          unrecognized_keys: :preserve,
          coerce: true
        ),
      materialization_handle:
        Zoi.string(
          description: "Opaque handle bound by provenance v2; copy unchanged when present."
        )
        |> Zoi.nullable()
        |> Zoi.optional(),
      provenance_ref:
        Zoi.string(
          description:
            "Signed ZAQ record reference; preserve all returned signed fields unchanged."
        )
    }
  end

  @doc false
  def zoi_record_from_map(%__MODULE__{} = record, _args, _opts), do: {:ok, record}

  def zoi_record_from_map(%{} = map, allow_handle_only?, _opts) do
    case restore_public_record(map, allow_handle_only?, false) do
      {:ok, record} -> {:ok, record}
      {:error, reason} -> {:error, "invalid Record provenance: #{inspect(reason)}"}
    end
  end

  def zoi_record_from_map(value, _args, _opts), do: {:ok, value}

  defp verify_serialized_record(
         %__MODULE__{kind: :file, content: nil, provenance_ref: nil} = record,
         true
       ) do
    Handle.verify(record.materialization_handle)
  end

  defp verify_serialized_record(record, _allow_handle_only?),
    do: __MODULE__.Provenance.verify(record)

  @doc "Returns the semantic schema marker used by agent-side Record processors."
  @spec semantic_type() :: :record
  def semantic_type, do: @semantic_type

  @doc "Rebuilds and verifies a Record from its JSON-safe public projection."
  @spec from_map(map()) :: {:ok, t()} | {:error, term()}
  def from_map(%{} = map), do: restore_public_record(map, false)
  def from_map(_map), do: {:error, :invalid_record}

  @doc """
  Restores the public fields of a Record from a trusted server checkpoint.

  The caller must establish that the snapshot came from a native Record. This
  function does not verify provenance or authenticate content. Use `from_map/1`
  for ordinary serialized input.
  """
  @spec from_trusted_snapshot(map()) :: {:ok, t()} | {:error, :invalid_record}
  def from_trusted_snapshot(%{} = snapshot), do: build_from_map(snapshot)

  defp restore_public_record(map, allow_handle_only?, restore_signed_parents? \\ true) do
    with {:ok, record} <- build_from_map(map, restore_signed_parents?),
         {:ok, _} <- verify_serialized_record(record, allow_handle_only?) do
      {:ok, record}
    end
  end

  defp build_from_map(%{} = map, restore_signed_parents? \\ true) do
    with id when is_binary(id) <- public_value(map, "id"),
         kind when not is_nil(kind) <- public_value(map, "kind"),
         {:ok, permissions} <- public_permissions(public_value(map, "permissions")) do
      {:ok,
       %__MODULE__{
         id: id,
         kind: normalize_kind(kind),
         content: public_value(map, "content"),
         name: public_value(map, "name"),
         parent_id: public_value(map, "parent_id"),
         parent_ids: public_parent_ids(map, restore_signed_parents?),
         mime_type: public_value(map, "mime_type"),
         path: public_value(map, "path"),
         url: public_value(map, "url"),
         size: public_value(map, "size"),
         description: public_value(map, "description"),
         icon: public_value(map, "icon"),
         created_at: public_value(map, "created_at"),
         modified_at: public_value(map, "modified_at"),
         change_type: normalize_existing_atom(public_value(map, "change_type")),
         lifecycle_state: normalize_existing_atom(public_value(map, "lifecycle_state")),
         deleted_at: public_value(map, "deleted_at"),
         permissions: permissions,
         owners: public_value(map, "owners") || [],
         attributes: public_value(map, "attributes") || %{},
         materialization_handle: public_value(map, "materialization_handle"),
         provenance_ref: public_value(map, "provenance_ref")
       }}
    else
      _ -> {:error, :invalid_record}
    end
  end

  defp public_parent_ids(map, restore_signed_parents?) do
    if Map.has_key?(map, "parent_ids") or Map.has_key?(map, :parent_ids) do
      public_value(map, "parent_ids") || []
    else
      case __MODULE__.Provenance.verify_ref(public_value(map, "provenance_ref")) do
        {:ok, %{"source" => _source}} when not restore_signed_parents? -> []
        {:ok, %{"parent_ids" => parent_ids}} -> parent_ids
        _ -> []
      end
    end
  end

  @doc "Returns the fields included in a Record's JSON projection, without encoding their values."
  @spec to_public_map(t()) :: map()
  def to_public_map(%__MODULE__{} = record) do
    record
    |> Map.from_struct()
    |> Map.take(@public_fields)
  end

  @doc "Returns the JSON-safe public metadata for a Record without materialized content."
  @spec metadata(t()) :: map()
  def metadata(%__MODULE__{} = record) do
    record
    |> to_public_map()
    |> Map.delete(:content)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), metadata_value(value)} end)
  end

  @doc """
  Returns bounded durable attachment metadata, never runtime capabilities or bytes.

  The source payload is opaque to this contract; its owning service validates it
  before hydration. Other provider attributes, paths and URLs are not persisted.
  """
  @spec attachment_metadata(t() | map() | term()) :: map()
  def attachment_metadata(record) when is_map(record) do
    descriptor =
      Enum.reduce([{"id", 4096}, {"name", 512}, {"mime_type", 255}], %{}, fn {key, max}, acc ->
        put_attachment_string(acc, key, public_value(record, key), max)
      end)

    descriptor =
      case public_value(record, "size") do
        size when is_integer(size) and size >= 0 -> Map.put(descriptor, "size", size)
        _ -> descriptor
      end

    descriptor =
      if public_value(record, "kind") in [:file, "file"],
        do: Map.put(descriptor, "kind", "file"),
        else: descriptor

    case attachment_source(public_value(record, "attributes")) do
      nil -> descriptor
      source -> Map.put(descriptor, "attributes", %{"materialization_source" => source})
    end
  end

  def attachment_metadata(_record), do: %{}

  defp put_attachment_string(acc, key, value, max)
       when is_binary(value) and byte_size(value) <= max do
    if String.valid?(value), do: Map.put(acc, key, value), else: acc
  end

  defp put_attachment_string(acc, _key, _value, _max), do: acc

  defp attachment_source(%{"materialization_source" => source}) when is_map(source) do
    with true <- durable_source_value?(source, 0),
         {:ok, json} <- Jason.encode(source),
         true <- byte_size(json) <= 16_384,
         {:ok, decoded} <- Jason.decode(json) do
      decoded
    else
      _ -> nil
    end
  rescue
    _ in [Protocol.UndefinedError, ArgumentError] -> nil
  end

  defp attachment_source(_attributes), do: nil

  defp durable_source_value?(_value, depth) when depth > 6, do: false

  defp durable_source_value?(value, depth) when is_map(value) and map_size(value) <= 32 do
    Enum.all?(value, fn {key, item} ->
      is_binary(key) and
        key not in ~w(content raw materialization_handle provenance_ref token password credentials event api_key access_token refresh_token secret private_key) and
        durable_source_value?(item, depth + 1)
    end)
  end

  defp durable_source_value?(value, depth) when is_list(value) and length(value) <= 32,
    do: Enum.all?(value, &durable_source_value?(&1, depth + 1))

  defp durable_source_value?(value, _depth),
    do:
      (is_binary(value) and byte_size(value) <= 4096) or is_number(value) or
        value in [nil, true, false]

  defp metadata_value(value) when is_atom(value), do: Atom.to_string(value)
  defp metadata_value(%__MODULE__{} = value), do: metadata(value)
  defp metadata_value(value) when is_list(value), do: Enum.map(value, &metadata_value/1)
  defp metadata_value(value), do: value

  defp public_permissions(nil), do: {:ok, nil}

  defp public_permissions(permissions) when is_list(permissions) do
    permissions
    |> Enum.reduce_while({:ok, []}, fn permission, {:ok, acc} ->
      case public_permission(permission) do
        {:ok, record} -> {:cont, {:ok, [record | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp public_permissions(_permissions), do: {:error, :invalid_record}

  defp public_permission(%__MODULE__{kind: :permission} = permission), do: {:ok, permission}

  defp public_permission(%{} = permission) do
    case build_from_map(permission) do
      {:ok, %__MODULE__{kind: :permission} = record} -> {:ok, record}
      _other -> {:error, :invalid_record}
    end
  end

  defp public_permission(_permission), do: {:error, :invalid_record}

  defp public_value(map, key) do
    if Map.has_key?(map, key) do
      Map.get(map, key)
    else
      Map.get(map, String.to_existing_atom(key))
    end
  end

  defp normalize_kind("file"), do: :file
  defp normalize_kind("folder"), do: :folder
  defp normalize_kind("permission"), do: :permission
  defp normalize_kind("spreadsheet"), do: :spreadsheet
  defp normalize_kind(kind), do: normalize_existing_atom(kind)

  defp normalize_existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end

  defp normalize_existing_atom(value), do: value

  @doc "Validates that a Zoi value is a canonical Record struct."
  @spec validate_zoi_type(term(), keyword()) :: :ok | {:error, String.t()}
  def validate_zoi_type(%__MODULE__{} = record, _opts) do
    case __MODULE__.Provenance.verify(record) do
      {:ok, _claims} -> :ok
      {:error, reason} -> {:error, "invalid Record provenance: #{inspect(reason)}"}
    end
  end

  def validate_zoi_type(_value, _opts), do: {:error, "expected %#{inspect(__MODULE__)}{}"}

  @doc "Zoi refine callback that validates only the native Record struct shape."
  @spec validate_zoi_record_struct(term(), keyword()) :: :ok | {:error, String.t()}
  def validate_zoi_record_struct(%__MODULE__{}, _opts), do: :ok

  def validate_zoi_record_struct(_value, _opts),
    do: {:error, "expected %#{inspect(__MODULE__)}{}"}
end
