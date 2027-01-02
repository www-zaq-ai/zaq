defmodule Zaq.Engine.Extension.ProviderCatalog do
  @moduledoc """
  A validated, generation-local snapshot advertised by the active Gateway.
  The snapshot does not confer any execution grants.
  """

  alias Zaq.Contracts.ExternalPermission
  alias Zaq.Engine.Extension.ProviderSchema
  alias Zaq.Engine.Extension.Rpc.Gateway.V1

  @max_entries 64
  @max_permissions 64
  @max_requirements 16
  @version ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,31}\z/
  defstruct revision: 0, entries: %{}, permissions: %{}, authoritative?: false

  @doc "Validates an entire newer snapshot and rejects semantic changes under the same version."
  def replace(
        %__MODULE__{},
        %V1.GatewayActionCatalog{actions: actions, permissions: permissions},
        _
      )
      when length(actions) > @max_entries or length(permissions) > @max_permissions,
      do: {:error, :resource_exhausted}

  def replace(
        %__MODULE__{revision: previous},
        %V1.GatewayActionCatalog{
          revision: revision,
          authoritative: false,
          actions: [],
          permissions: []
        },
        _bindings?
      )
      when revision > previous,
      do: {:ok, %__MODULE__{revision: revision}}

  def replace(
        %__MODULE__{} = previous,
        %V1.GatewayActionCatalog{revision: revision, authoritative: true} = wire,
        bindings?
      )
      when revision > previous.revision do
    with {:ok, definitions} <- permissions(wire.permissions),
         {:ok, entries} <- entries(wire.actions, definitions, bindings?),
         true <-
           Enum.all?(entries, fn {key, entry} -> compatible?(previous.entries[key], entry) end) do
      {:ok,
       %__MODULE__{
         revision: revision,
         entries: entries,
         permissions: definitions,
         authoritative?: true
       }}
    else
      _ -> {:error, :invalid_envelope}
    end
  end

  def replace(_previous, _catalog, _bindings?), do: {:error, :invalid_envelope}

  @doc "Identifies a Gateway Action by its key, version and exact structural contract."
  def reference(key, version, contract) do
    identity = :erlang.term_to_binary({key, version, contract}, [:deterministic])
    "external-action:" <> Base.encode16(:crypto.hash(:sha256, identity), case: :lower)
  end

  @doc "Returns the exact structural contract used to pin authorized targets."
  def contract(entry),
    do:
      {ProviderSchema.contract(entry.input_schema), ProviderSchema.contract(entry.output_schema)}

  @doc "Projects a target's structural identity without granting authority to execute it."
  def target(key, entry),
    do: %{key: key, version: entry.version, contract: contract(entry)}

  defp compatible?(%{version: version} = previous, %{version: version} = entry),
    do: contract(previous) == contract(entry)

  defp compatible?(_previous, _entry), do: true

  defp permissions(permissions) do
    Enum.reduce_while(permissions, {:ok, %{}}, fn permission, {:ok, definitions} ->
      with %V1.ExternalPermission{key: key} <- permission,
           true <- valid_permission?(permission) and not Map.has_key?(definitions, key) do
        definition =
          Map.take(permission, [:key, :label, :description, :category, :display_order, :available])

        {:cont, {:ok, Map.put(definitions, key, definition)}}
      else
        _ ->
          {:halt, {:error, :invalid_envelope}}
      end
    end)
  end

  defp valid_permission?(permission) do
    ExternalPermission.key?(permission.key) and
      ExternalPermission.text?(:label, permission.label) and
      ExternalPermission.text?(:description, permission.description) and
      ExternalPermission.text?(:category, permission.category) and
      permission.display_order in 0..4_294_967_295 and is_boolean(permission.available)
  end

  defp entries(actions, definitions, bindings?) do
    Enum.reduce_while(actions, {:ok, %{}}, fn action, {:ok, entries} ->
      with {:ok, entry} <- entry(action, definitions, bindings?),
           false <- Map.has_key?(entries, entry.key) do
        {:cont, {:ok, Map.put(entries, entry.key, entry)}}
      else
        _ -> {:halt, {:error, :invalid_envelope}}
      end
    end)
  end

  defp entry(
         %{metadata: %{key: key, name: name, description: description, version: version}} = action,
         definitions,
         bindings?
       ) do
    with {:ok, access} <- access(Map.get(action, :provider_access), bindings?),
         true <- ExternalPermission.key?(key),
         true <- is_binary(version) and Regex.match?(@version, version),
         true <- ProviderSchema.text?(name, 128) and ProviderSchema.text?(description, 512),
         {:ok, input_schema} <- ProviderSchema.decode(action.input_schema_json),
         {:ok, output_schema} <- ProviderSchema.decode(action.output_schema_json),
         {:ok, requirements} <- requirements(action.required_permissions, definitions) do
      {:ok,
       %{
         key: key,
         version: version,
         name: name,
         description: description,
         access: access,
         required_permissions: requirements,
         input_schema: input_schema,
         output_schema: output_schema
       }}
    else
      _ -> {:error, :invalid_envelope}
    end
  end

  defp entry(_, _, _), do: {:error, :invalid_envelope}

  defp requirements(keys, definitions) when length(keys) <= @max_requirements do
    if Enum.uniq(keys) == keys and Enum.all?(keys, &Map.has_key?(definitions, &1)),
      do: {:ok, Enum.sort(keys)},
      else: {:error, :invalid_envelope}
  end

  defp requirements(_, _), do: {:error, :invalid_envelope}

  defp access(nil, _bindings?), do: {:ok, nil}
  defp access(:PROVIDER_ACCESS_UNSPECIFIED, true), do: {:ok, nil}
  defp access(:PROVIDER_ACCESS_READ_ONLY, true), do: {:ok, :read_only}
  defp access(:PROVIDER_ACCESS_MUTATING, true), do: {:ok, :mutating}
  defp access(_, _), do: {:error, :invalid_envelope}
end
