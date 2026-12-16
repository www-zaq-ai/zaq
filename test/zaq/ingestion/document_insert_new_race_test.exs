defmodule Zaq.Ingestion.DocumentInsertNewRaceTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.Document

  test "returns stale_refresh when a conflicting document disappears before lookup" do
    source = "tracked/stale-#{System.unique_integer([:positive])}.md"
    assert {:ok, existing} = Document.create(%{source: source, content: "original"})

    handler = make_ref()
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:zaq, :repo, :query],
        fn _, _, metadata, _ ->
          if self() == owner and metadata.source == "documents" and
               metadata.query =~ ~s(INSERT INTO "documents") and
               metadata.query =~ "ON CONFLICT" and
               match?({:ok, %{num_rows: 0}}, metadata.result) do
            result = Document.delete(existing)
            send(owner, {handler, result})
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert Document.insert_new(%{source: source, content: "replacement"}) ==
             {:error, :stale_refresh}

    assert_received {^handler, {:ok, %{id: deleted_id}}}
    assert deleted_id == existing.id
    assert Document.get_by_source(source) == nil
  end
end
