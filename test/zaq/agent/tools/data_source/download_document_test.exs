defmodule Zaq.Agent.Tools.DataSource.DownloadDocumentTest do
  use Zaq.DataCase, async: true

  alias Jido.Action.Schema
  alias Zaq.Agent.Tools.DataSource.DownloadDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Materialization
  alias Zaq.Storage.Materializers.DiskDocument

  defmodule StubNodeRouter do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts} = event) do
      send(self(), {:dispatch, event.next_hop.destination, opts[:action], params})

      %{
        event
        | response: {:ok, %{record: signed_record(params)}}
      }
    end

    defp signed_record(params) do
      record = %Record{
        id: params["file_id"],
        kind: :file,
        content: "abc",
        attributes: %{
          "provider" => "google_drive",
          "config_id" => params["config_id"],
          "provider_record_id" => params["file_id"]
        }
      }

      {:ok, record} =
        Provenance.seal(record, %{
          "provider" => "google_drive",
          "config_id" => params["config_id"]
        })

      record
    end
  end

  defmodule ErrorNodeRouter do
    def dispatch(%Event{} = event), do: %{event | response: {:error, :timeout}}
  end

  defmodule UnexpectedNodeRouter do
    def dispatch(%Event{} = event), do: %{event | response: :weird_response}
  end

  describe "schema" do
    test "is a valid Zoi action schema" do
      assert :ok = Schema.validate_config_schema(DownloadDocument.schema())
      assert is_map(Schema.to_json_schema(DownloadDocument.schema()))
    end

    test "accepts a materialization handle input" do
      assert :ok = DownloadDocument.validate_input_mode(%{materialization_handle: "handle"})
    end

    test "rejects simultaneous record and materialization handle input modes" do
      assert {:error, "provide either record or materialization_handle"} =
               DownloadDocument.validate_input_mode(%{
                 "record" => %{"id" => "f1"},
                 "materialization_handle" => "handle"
               })
    end

    test "rejects missing and provider/document_id input modes" do
      message = "provide materialization_handle"

      assert {:error, ^message} = DownloadDocument.validate_input_mode(%{})

      assert {:error, ^message} =
               DownloadDocument.validate_input_mode(%{provider: "google_drive"})

      assert {:error, ^message} = DownloadDocument.validate_input_mode(%{document_id: "f1"})

      assert {:error, ^message} =
               DownloadDocument.validate_input_mode(%{
                 provider: "google_drive",
                 document_id: "f1"
               })
    end

    test "pre-validation converts map params using the action schema" do
      assert {:ok, converted} =
               DownloadDocument.on_before_validate_params(%{
                 "materialization_handle" => "handle",
                 "document_mime_type" => "text/markdown",
                 "export_mime_type" => "text/plain",
                 "ignored" => "kept"
               })

      assert converted.materialization_handle == "handle"
      assert converted.document_mime_type == "text/markdown"
      assert converted.export_mime_type == "text/plain"
      assert converted["ignored"] == "kept"
    end

    test "pre-validation preserves non-map params" do
      assert {:ok, :raw_params} = DownloadDocument.on_before_validate_params(:raw_params)
    end

    test "rejects non-object input mode" do
      assert {:error, "download_document input must be an object"} =
               DownloadDocument.validate_input_mode(:raw_params)

      assert {:error, "download_document input must be an object"} =
               DownloadDocument.validate_input_mode(nil)
    end
  end

  test "materializes a signed handle" do
    assert {:ok, handle} =
             Materialization.issue("data_source_document", %{
               "provider" => "google_drive",
               "file_id" => "f1"
             })

    assert {:ok, %{record: %Record{} = record}} =
             DownloadDocument.run(%{materialization_handle: handle}, %{
               node_router: StubNodeRouter
             })

    assert record.id == "f1"
    assert record.content == "abc"
    assert_received {:dispatch, :channels, :data_source_download_document, %{"file_id" => "f1"}}
  end

  test "materializes a serialized source record and retains its metadata" do
    assert {:ok, handle} =
             Materialization.issue("data_source_document", %{
               "provider" => "google_drive",
               "file_id" => "f1",
               "config_id" => "config-1"
             })

    source_record = %Record{
      id: "f1",
      kind: :file,
      name: "Quarterly report",
      parent_id: "folder-1",
      parent_ids: ["folder-1"],
      content: nil,
      materialization_handle: handle,
      attributes: %{
        "provider" => "google_drive",
        "config_id" => "config-1",
        "provider_record_id" => "f1"
      }
    }

    assert {:ok, sealed_record} =
             Provenance.seal(source_record, %{
               "provider" => "google_drive",
               "config_id" => "config-1"
             })

    assert {:ok, provenance_ref} =
             Provenance.without_materialization_handle(sealed_record.provenance_ref)

    payload = sealed_record |> Jason.encode!() |> Jason.decode!()

    assert {:ok,
            %{
              record:
                %Record{
                  kind: :file,
                  id: "f1",
                  content: "abc",
                  name: "Quarterly report",
                  parent_id: "folder-1",
                  parent_ids: ["folder-1"],
                  materialization_handle: nil,
                  provenance_ref: ^provenance_ref
                } = downloaded
            }} =
             DownloadDocument.run(%{"record" => payload}, %{node_router: StubNodeRouter})

    assert {:ok, _claims} = Provenance.verify(downloaded)

    assert_received {:dispatch, :channels, :data_source_download_document,
                     %{"config_id" => "config-1", "file_id" => "f1"}}
  end

  test "rejects an invalid serialized source record before dispatch" do
    assert {:error, :invalid_download_record} =
             DownloadDocument.run(%{record: %{"id" => "f1"}}, %{node_router: StubNodeRouter})

    refute_received {:dispatch, _, _, _}
  end

  test "materializes a signed handle with MIME representation options" do
    assert {:ok, handle} =
             Materialization.issue("data_source_document", %{
               "provider" => "google_drive",
               "file_id" => "f1"
             })

    assert {:ok, %{record: %Record{} = record}} =
             DownloadDocument.run(
               %{
                 materialization_handle: handle,
                 document_mime_type: "application/vnd.google-apps.document",
                 export_mime_type: "text/plain"
               },
               %{node_router: StubNodeRouter}
             )

    assert record.id == "f1"
    assert record.content == "abc"

    assert_received {:dispatch, :channels, :data_source_download_document,
                     %{
                       "file_id" => "f1",
                       "document_mime_type" => "application/vnd.google-apps.document",
                       "export_mime_type" => "text/plain"
                     }}
  end

  test "returns formatted errors" do
    assert {:ok, handle} =
             Materialization.issue("data_source_document", %{
               "provider" => "google_drive",
               "file_id" => "f1"
             })

    assert {:error, "Record materialization failed: :timeout"} =
             DownloadDocument.run(%{materialization_handle: handle}, %{
               node_router: ErrorNodeRouter
             })

    assert {:error,
            "Record materialization failed: unexpected materialize response :weird_response"} =
             DownloadDocument.run(%{materialization_handle: handle}, %{
               node_router: UnexpectedNodeRouter
             })
  end

  test "run returns an error when params do not contain a valid mode" do
    assert {:error, "Provide materialization_handle"} = DownloadDocument.run(%{}, %{})

    assert {:error, "Provide materialization_handle"} =
             DownloadDocument.run(%{provider: "google_drive"}, %{})
  end

  # ── unmaterialized bridges (disk) ───────────────────────────────────────────

  describe "run/2 against a bridge answering unmaterialized" do
    # Stands in for the disk data source: the channels hop answers with metadata only, and
    # the bytes come back through a second hop straight to ingestion.
    defmodule DiskNodeRouter do
      @moduledoc false

      @files %{
        "guide.md" => {"text/markdown", "# guide", %{}},
        "deck.pdf" => {"application/pdf", "JVBERi0=", %{"encoding" => "base64"}}
      }

      def dispatch(%Event{request: %{provider: "disk", params: params}, opts: opts} = event) do
        file_id = params["file_id"]
        send(self(), {:first_hop, event.next_hop.destination, opts[:action], params})
        {mime_type, _content, _attributes} = Map.fetch!(@files, file_id)

        %{
          event
          | response:
              {:ok,
               %{
                 record: %Record{
                   id: file_id,
                   kind: :file,
                   name: file_id,
                   mime_type: mime_type,
                   content: nil,
                   attributes: %{"provider" => "disk"},
                   materialization_handle: disk_handle(file_id)
                 }
               }}
        }
      end

      # The second hop reads bytes off a volume and answers with those alone; the record the
      # first hop returned is what carries identity and metadata.
      def dispatch(%Event{request: %{file_id: file_id}, opts: opts} = event) do
        send(self(), {:second_hop, event.next_hop.destination, opts[:action], file_id})
        {_mime_type, content, attributes} = Map.fetch!(@files, file_id)

        %{
          event
          | response: {:ok, %{content: content, encoding: attributes["encoding"]}}
        }
      end

      defp disk_handle(file_id) do
        {:ok, handle} = DiskDocument.issue(file_id)
        handle
      end
    end

    defmodule DiskFirstHopErrorRouter do
      @moduledoc false

      def dispatch(%Event{request: %{provider: "disk"}} = event) do
        send(self(), :first_hop)
        %{event | response: {:error, :not_found}}
      end

      def dispatch(%Event{} = event) do
        send(self(), :second_hop)
        %{event | response: {:ok, %{}}}
      end
    end

    test "takes the second hop and returns text content for a text file" do
      {:ok, handle} = DiskDocument.issue("guide.md")

      assert {:ok, %{record: %Record{} = record}} =
               DownloadDocument.run(%{materialization_handle: handle}, %{
                 node_router: DiskNodeRouter
               })

      assert record.content == "# guide"
      refute Map.has_key?(record.attributes, "encoding")

      assert_received {:second_hop, :storage, :materialize_document, "guide.md"}
    end

    test "Jido.Exec accepts materialized output records without provenance" do
      assert {:ok, handle} = DiskDocument.issue("guide.md")

      assert {:ok, %{record: %Record{} = record}} =
               Jido.Exec.run(DownloadDocument, %{materialization_handle: handle}, %{
                 node_router: DiskNodeRouter
               })

      assert record.content == "# guide"
      assert record.provenance_ref == nil
    end

    test "returns base64 content for a binary file, flagged in attributes" do
      {:ok, handle} = DiskDocument.issue("deck.pdf")

      assert {:ok, %{record: %Record{} = record}} =
               DownloadDocument.run(%{materialization_handle: handle}, %{
                 node_router: DiskNodeRouter
               })

      assert record.attributes["encoding"] == "base64"
      assert Base.decode64!(record.content) == "%PDF-"
    end

    test "a provider answering with content directly takes exactly one hop" do
      assert {:ok, handle} =
               Materialization.issue("data_source_document", %{
                 "provider" => "google_drive",
                 "file_id" => "f1"
               })

      assert {:ok, %{record: %Record{id: "f1", content: "abc"}}} =
               DownloadDocument.run(%{materialization_handle: handle}, %{
                 node_router: StubNodeRouter
               })

      assert_received {:dispatch, :channels, :data_source_download_document, %{"file_id" => "f1"}}

      refute_received {:dispatch, _destination, _action, _params}
    end

    test "an error on the first hop is prefixed and no second hop is attempted" do
      {:ok, handle} =
        Materialization.issue("data_source_document", %{
          "provider" => "disk",
          "file_id" => "guide.md"
        })

      assert {:error, "Record materialization failed: :not_found"} =
               DownloadDocument.run(%{materialization_handle: handle}, %{
                 node_router: DiskFirstHopErrorRouter
               })

      assert_received :first_hop
      refute_received :second_hop
    end
  end
end
