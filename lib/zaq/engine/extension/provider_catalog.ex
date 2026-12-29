defmodule Zaq.Engine.Extension.ProviderCatalog do
  @moduledoc """
  A validated, generation-local snapshot advertised by the active Gateway.
  The snapshot does not confer any execution grants.
  """

  alias Zaq.Engine.Extension.{ProviderSchema, Rpc.Gateway.V1.GatewayActionCatalog}

  @max_entries 64
  @key ~r/\Agateway(?:\.[a-z][a-z0-9_]{0,31}){2,7}\z/
  @version ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,31}\z/
  defstruct revision: 0, entries: %{}

  @doc "Validates an entire newer snapshot and rejects semantic changes under the same version."
  def replace(%__MODULE__{}, %GatewayActionCatalog{actions: actions})
      when length(actions) > @max_entries,
      do: {:error, :resource_exhausted}

  def replace(%__MODULE__{} = previous, %GatewayActionCatalog{
        revision: revision,
        actions: actions
      })
      when revision > previous.revision do
    with {:ok, entries} <- entries(actions),
         true <-
           Enum.all?(entries, fn {key, entry} -> compatible?(previous.entries[key], entry) end) do
      {:ok, %__MODULE__{revision: revision, entries: entries}}
    else
      _ -> {:error, :invalid_envelope}
    end
  end

  def replace(_previous, _catalog), do: {:error, :invalid_envelope}

  @doc "Pins a Gateway declaration across reconnects within its operator-bound trust epoch."
  def reference(owner, key, version, contract) do
    identity = :erlang.term_to_binary({owner, key, version, contract}, [:deterministic])
    "external-action:" <> Base.encode16(:crypto.hash(:sha256, identity), case: :lower)
  end

  @doc "Returns the exact structural contract used to pin authorized targets."
  def contract(entry),
    do:
      {ProviderSchema.contract(entry.input_schema), ProviderSchema.contract(entry.output_schema)}

  defp compatible?(%{version: version} = previous, %{version: version} = entry),
    do: contract(previous) == contract(entry)

  defp compatible?(_previous, _entry), do: true

  defp entries(actions) do
    Enum.reduce_while(actions, {:ok, %{}}, fn action, {:ok, entries} ->
      with {:ok, entry} <- entry(action),
           false <- Map.has_key?(entries, entry.key) do
        {:cont, {:ok, Map.put(entries, entry.key, entry)}}
      else
        _ -> {:halt, {:error, :invalid_envelope}}
      end
    end)
  end

  defp entry(
         %{metadata: %{key: key, name: name, description: description, version: version}} = action
       ) do
    with true <- is_binary(key) and byte_size(key) <= 128 and Regex.match?(@key, key),
         true <- is_binary(version) and Regex.match?(@version, version),
         true <- ProviderSchema.text?(name, 128) and ProviderSchema.text?(description, 512),
         {:ok, input_schema} <- ProviderSchema.decode(action.input_schema_json),
         {:ok, output_schema} <- ProviderSchema.decode(action.output_schema_json) do
      {:ok,
       %{
         key: key,
         version: version,
         name: name,
         description: description,
         input_schema: input_schema,
         output_schema: output_schema
       }}
    else
      _ -> {:error, :invalid_envelope}
    end
  end

  defp entry(_), do: {:error, :invalid_envelope}
end
