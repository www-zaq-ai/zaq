defmodule Zaq.Engine.Extension.UI.CatalogCache do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiDiscover
  alias Zaq.Engine.Extension.UI.Catalog

  defstruct [:offer, :placement, :pending, refresh?: false, result: {:error, :unavailable}]

  def new({%UiDiscover{} = offer, placement}) when is_list(placement),
    do: %__MODULE__{offer: offer, placement: placement, refresh?: true}

  def new(nil), do: %__MODULE__{}

  def reset(cache), do: %{invalidate(cache) | pending: nil}

  def invalidate(cache) do
    %{cache | refresh?: not is_nil(cache.offer), result: {:error, :unavailable}}
  end

  def install(%{pending: context} = cache, context, context, result) do
    %{cache | pending: nil, result: validate(cache, result)}
  end

  def install(%{pending: context} = cache, context, _current, _result),
    do: %{cache | pending: nil}

  def install(cache, _context, _current, _result), do: cache

  defp validate(cache, {:ok, %{effect: {:manifest, manifest}}}),
    do: Catalog.validate(manifest, cache.offer, cache.placement)

  defp validate(_cache, {:ok, %{effect: {:error_code, _}}}), do: {:error, :unavailable}
  defp validate(_cache, {:error, _} = error), do: error
end
