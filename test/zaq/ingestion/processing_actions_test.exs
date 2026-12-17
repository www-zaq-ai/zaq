defmodule Zaq.Ingestion.ProcessingActionsTest do
  use Zaq.DataCase, async: false

  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Embedding.Client
  alias Zaq.Ingestion.{Chunk, Document, ExternalSource, ProcessingActions}
  alias Zaq.SystemConfigFixtures

  setup {Req.Test, :verify_on_exit!}

  defmodule FailureAction do
    use Jido.Action,
      name: "processing_actions_test_failure",
      schema: [mode: [type: :atom, required: true]]

    alias Jido.Action.Error, as: ActionError

    @impl Jido.Action
    def run(%{mode: :structured}, _context), do: {:error, :processing_failed}

    def run(%{mode: :message}, _context) do
      {:error, ActionError.execution_error("processing failed")}
    end
  end

  test "normalizes and does not persist a storage dimension error" do
    dimension = 1536
    SystemConfigFixtures.seed_embedding_config(%{model: "storage-model", dimension: dimension})
    :ok = Chunk.create_table(dimension)
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}

    record = %Record{
      id: "processing-actions-dimension",
      kind: :file,
      name: "source.pdf",
      permissions: [],
      attributes: %{"provider" => "google_drive", "config_id" => "42"}
    }

    {:ok, record} =
      Provenance.seal(record, %{
        "provider" => "google_drive",
        "config_id" => 42,
        "source_metadata" => %{"name" => record.name}
      })

    attempt_id = Ecto.UUID.generate()

    item = %{
      chunk: %{
        chunk_index: 1,
        content: "Example chunk",
        section_path: [],
        metadata: %{}
      },
      embedding: %{
        chunk_index: 1,
        model: "storage-model",
        dimension: 1,
        vector: [0.1]
      }
    }

    assert {:error, :dimension_mismatch} =
             ProcessingActions.store(attempt_id, item, context, %{
               record: record,
               markdown: "Example chunk"
             })

    assert %Document{chunk_refresh_id: ^attempt_id} =
             document = Document.get_by_source(ExternalSource.source(record))

    assert Chunk.get_by_index(document.id, 1) == nil
  end

  test "maps a provider vector with the wrong dimension to the worker error" do
    SystemConfigFixtures.seed_embedding_config(%{model: "configured-model", dimension: 16})

    Req.Test.expect(Client, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body)["input"] == "Example text"
      Req.Test.json(conn, %{"data" => [%{"index" => 0, "embedding" => [0.1]}]})
    end)

    assert {:error, :dimension_mismatch} =
             ProcessingActions.embed(%{chunk_index: 3, embedding_input: "Example text"})
  end

  test "returns the structured reason from an execution failure" do
    assert {:error, :processing_failed} =
             ProcessingActions.execute(FailureAction, %{mode: :structured}, %{})
  end

  test "returns the message when an execution failure has no structured reason" do
    assert {:error, "processing failed"} =
             ProcessingActions.execute(FailureAction, %{mode: :message}, %{})
  end
end
