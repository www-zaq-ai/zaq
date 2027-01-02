defmodule Zaq.Engine.Extension.ProviderCatalogSync do
  @moduledoc """
  Orders authoritative catalog updates on one stream without blocking its reader.

  Every accepted snapshot is reconciled in order: coalescing an omission and a
  reintroduction could accidentally carry retired grants into the new definition.
  """

  alias Zaq.Engine.Extension.ProviderContracts

  @max_waiting 8
  defstruct task: nil, waiting: [], latest: nil

  def enqueue(nil, id, catalog, generation) do
    {:ok, %__MODULE__{task: start(id, catalog, generation), latest: catalog}}
  end

  def enqueue(%__MODULE__{waiting: waiting} = sync, id, catalog, _generation)
      when length(waiting) < @max_waiting do
    {:ok, %{sync | waiting: waiting ++ [{id, catalog}], latest: catalog}}
  end

  def enqueue(_sync, _id, _catalog, _generation), do: {:error, :resource_exhausted}

  def complete(%__MODULE__{waiting: []}, _generation), do: nil

  def complete(%__MODULE__{waiting: [{id, catalog} | waiting]} = sync, generation) do
    %{sync | task: start(id, catalog, generation), waiting: waiting}
  end

  def cancel(nil), do: :ok
  def cancel(%__MODULE__{task: task}), do: Task.shutdown(task, :brutal_kill)

  defp start(id, catalog, generation) do
    Task.Supervisor.async_nolink(Zaq.TaskSupervisor, fn ->
      {id, catalog, ProviderContracts.publish(catalog, generation)}
    end)
  end
end
