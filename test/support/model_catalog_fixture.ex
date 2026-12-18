defmodule Zaq.TestSupport.ModelCatalogFixture do
  @moduledoc """
  Provides model catalog fixtures for synchronous tests.

  `minimal_source_opts!/0` writes a base snapshot for tests of the loader.
  `add_models!/1` adds explicit metadata to the loaded catalog and restores it
  when the test exits.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Adds models with distinct provider/ID pairs without changing ReqLLM providers."
  def add_models!(additional_models) do
    %{models: models, filters: filters} = snapshot = LLMDB.Store.snapshot()
    opts = LLMDB.Store.last_opts()
    on_exit(fn -> LLMDB.Store.put!(snapshot, opts) end)

    existing_models = models |> Map.values() |> List.flatten()

    catalog =
      LLMDB.Catalog.with_runtime_view(snapshot, existing_models ++ additional_models, filters)

    LLMDB.Store.put!(catalog, opts)
  end

  def minimal_source_opts! do
    {:ok, provider} = LLMDB.provider(:openai)
    {:ok, model} = LLMDB.model(:openai, "gpt-4.1-mini")
    path = Path.join(System.tmp_dir!(), "zaq-catalog-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(path) end)

    LLMDB.Snapshot.write!(
      path,
      LLMDB.Snapshot.from_engine_snapshot(%{
        version: 2,
        generated_at: DateTime.to_iso8601(DateTime.utc_now()),
        providers: %{
          "openai" => Map.put(Map.from_struct(provider), :models, %{model.id => model})
        }
      })
    )

    [snapshot_source: {:file, path}]
  end
end
