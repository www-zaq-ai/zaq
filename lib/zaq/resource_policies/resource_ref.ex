defmodule Zaq.ResourcePolicies.ResourceRef do
  @moduledoc """
  Canonical, allowlisted resource-policy target coordinates.

  Reuses ResourcePermission type names, not the aliases in the agent query tool.
  Coordinates identify targets; they neither prove existence nor grant access.
  Data-source documents and folders reuse their source owner's permission target:
  mounted Storage entries use StorageEntry with a stable catalog UUID, regardless
  of ingestion. Kind, provider/configuration scope, existence and ancestry remain
  owner-verified facts, not claims inferred from a path or from this validator.

  An Ingestion.Document is derived content, not a separately editable policy
  target. Resolving its verified source binding and supporting additional source
  owners belongs to the subsequent resolver increment. Unresolved document
  references are errors, never an unset/default policy or an ingestion-id fallback.
  """

  @modules %{
    Zaq.Agent.ConfiguredAgent => "configured_agent",
    Zaq.System.AIProviderCredential => "ai_provider_credential",
    Zaq.Agent.MCP.Endpoint => "endpoint",
    Zaq.Accounts.Person => "person",
    Zaq.Accounts.Team => "team",
    Zaq.Engine.ChannelConfig => "channel_config",
    Zaq.Engine.RetrievalChannel => "retrieval_channel",
    Zaq.Engine.Workflows.Workflow => "workflow",
    Zaq.Permissions.ResourcePolicy => "resource_policy"
  }
  @types Map.values(@modules)
  @clearance_types ~w(person team ai_provider_credential endpoint agent_tool channel_config)
  @tool_key_length 128
  @max_id 9_223_372_036_854_775_807
  @source_providers ~w(google_drive sharepoint)
  @max_source_id_bytes 2048
  @max_source_ref_bytes 2337

  @type t :: {String.t(), String.t()}

  @doc "Validates and normalizes registered struct or tuple coordinates."
  @spec new(term()) :: {:ok, t()} | {:error, :invalid_resource | :unresolved_source}
  def new(%Zaq.Ingestion.Document{id: id}), do: new({"document", id})
  def new(%Zaq.Storage.StorageEntry{id: id}), do: new({"storage_entry", id})

  def new(%{__struct__: module, id: id}) do
    case Map.fetch(@modules, module) do
      {:ok, type} -> new({type, id})
      :error -> invalid()
    end
  end

  def new({"document", id}) do
    case numeric_id(id) do
      {:ok, _id} -> {:error, :unresolved_source}
      :error -> invalid()
    end
  end

  def new({"storage_entry", id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, ^id} when byte_size(id) == 36 -> {:ok, {"storage_entry", id}}
      _ -> invalid()
    end
  end

  def new({"data_source", _encoded_id} = ref) do
    with {:ok, %{provider: provider, config_id: config_id, provider_record_id: native_id}} <-
           decode_data_source(ref) do
      data_source(provider, config_id, native_id)
    end
  end

  def new({type, "default"}) when type in ["configured_agent", "ai_provider_credential"],
    do: {:ok, {type, "default"}}

  def new({"agent_tool", key} = ref)
      when is_binary(key) and byte_size(key) in 1..@tool_key_length do
    if String.valid?(key) and Regex.match?(~r/\A[a-z0-9_]+(?:[.-][a-z0-9_]+)*\z/, key),
      do: {:ok, ref},
      else: invalid()
  end

  def new({type, id}) when type in @types do
    case numeric_id(id) do
      {:ok, normalized} -> {:ok, {type, normalized}}
      :error -> invalid()
    end
  end

  def new(_), do: invalid()

  @doc "Whether a canonical target type can carry a configurable clearance override."
  @spec clearance_eligible?(t()) :: boolean()
  def clearance_eligible?({type, _id}), do: type in @clearance_types

  @doc "Checks the governed types available for explicit type-wide visibility."
  @spec visibility_type?(term()) :: boolean()
  def visibility_type?(type),
    do: type in @types or type in ~w(agent_tool source_file source_folder)

  @doc """
  Encodes a native source permission target without checking its existence.

  The `data_source` ID is `v1:` followed by the byte length, `:`, and bytes of
  each of provider, canonical configuration ID, and native record ID, in order.
  For example, `data_source("google_drive", 12, "a/b")` returns
  `{:ok, {"data_source", "v1:12:google_drive2:123:a/b"}}`.
  Native IDs are valid UTF-8, contain no NUL, and are 1..2048 bytes; their
  whitespace, slashes, delimiters and case are preserved exactly. Disk always
  uses its `storage_entry` UUID instead of this external coordinate.
  """
  @spec data_source(term(), term(), term()) :: {:ok, t()} | {:error, :invalid_resource}
  def data_source(provider, config_id, native_id) do
    with true <- valid_source_provider?(provider),
         {:ok, normalized_config_id} <- numeric_id(config_id),
         true <- valid_native_id?(native_id) do
      encoded =
        "v1:" <>
          encode_source_field(provider) <>
          encode_source_field(normalized_config_id) <>
          encode_source_field(native_id)

      {:ok, {"data_source", encoded}}
    else
      _ -> invalid()
    end
  end

  @doc "Decodes a canonical native source coordinate; never verifies source existence or ownership."
  @spec decode_data_source(term()) ::
          {:ok, %{provider: String.t(), config_id: String.t(), provider_record_id: String.t()}}
          | {:error, :invalid_resource}
  def decode_data_source({"data_source", "v1:" <> fields})
      when byte_size(fields) <= @max_source_ref_bytes - 3 do
    with {:ok, provider, remaining} <- decode_source_field(fields, 255),
         {:ok, config_id, remaining} <- decode_source_field(remaining, 19),
         {:ok, native_id, ""} <- decode_source_field(remaining, @max_source_id_bytes),
         true <- valid_source_provider?(provider),
         {:ok, ^config_id} <- numeric_id(config_id),
         true <- valid_native_id?(native_id) do
      {:ok, %{provider: provider, config_id: config_id, provider_record_id: native_id}}
    else
      _ -> invalid()
    end
  end

  def decode_data_source(_), do: invalid()

  @doc "Returns an allowlisted native target schema; source existence stays with its owner."
  @spec target_schema(t()) :: {:ok, module()} | {:error, :unresolved_source}
  def target_schema({type, _id}) do
    case Enum.find(@modules, fn {_module, registered_type} -> registered_type == type end) do
      {module, _type} -> {:ok, module}
      nil -> {:error, :unresolved_source}
    end
  end

  @doc "Stable policy identity for the default answering configuration."
  @spec default_agent() :: t()
  def default_agent, do: {"configured_agent", "default"}

  @doc "Stable policy identity for an explicitly selected built-in provider configuration."
  @spec default_provider() :: t()
  def default_provider, do: {"ai_provider_credential", "default"}

  defp numeric_id(id) when is_integer(id) and id > 0 and id <= @max_id,
    do: {:ok, Integer.to_string(id)}

  defp numeric_id(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {integer, ""} when integer > 0 and integer <= @max_id ->
        if Integer.to_string(integer) == id, do: {:ok, id}, else: :error

      _ ->
        :error
    end
  end

  defp numeric_id(_), do: :error

  defp valid_source_provider?(provider), do: provider in @source_providers

  defp valid_native_id?(id) when is_binary(id) do
    byte_size(id) in 1..@max_source_id_bytes and String.valid?(id) and
      :binary.match(id, <<0>>) == :nomatch
  end

  defp valid_native_id?(_), do: false

  defp encode_source_field(field), do: Integer.to_string(byte_size(field)) <> ":" <> field

  defp decode_source_field(bytes, max_length) do
    case :binary.match(bytes, ":") do
      {separator, 1} when separator <= 4 ->
        length_digits = binary_part(bytes, 0, separator)
        remaining = binary_part(bytes, separator + 1, byte_size(bytes) - separator - 1)

        with {:ok, canonical_length} <- numeric_id(length_digits),
             {length, ""} <- Integer.parse(canonical_length),
             true <- length <= max_length and byte_size(remaining) >= length do
          field = binary_part(remaining, 0, length)
          rest = binary_part(remaining, length, byte_size(remaining) - length)
          {:ok, field, rest}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp invalid, do: {:error, :invalid_resource}
end
