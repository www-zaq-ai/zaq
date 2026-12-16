defmodule Zaq.Agent.Tools.DataSource.UpdateDocumentTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.Tools.DataSource.UpdateDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event

  defmodule StubNodeRouter do
    def dispatch(%Event{
          request: %{record: %Record{} = record, params: params},
          opts: opts,
          actor: actor
        }) do
      send(self(), {:dispatch, opts[:action], record, params, actor, opts})

      %{
        Event.new(%{}, :channels)
        | response: {:ok, %{status: "updated", record: %{record | name: params["name"]}}}
      }
    end
  end

  defmodule PathNodeRouter do
    def dispatch(%Event{opts: opts, request: request, actor: actor} = event) do
      send(self(), {opts[:action], request, actor})
      %{event | response: {:ok, %{record: request.record}}}
    end
  end

  defmodule ErrorNodeRouter do
    def dispatch(%Event{}), do: %{Event.new(%{}, :channels) | response: {:error, :timeout}}
  end

  defmodule UnexpectedNodeRouter do
    def dispatch(%Event{request: %{record: %Record{attributes: attributes}}} = event) do
      %{event | response: Map.get(attributes, "update_response", :ok)}
    end
  end

  defp record(attrs \\ %{}) do
    %Record{
      id: "f1",
      kind: :file,
      attributes: %{"provider" => "google_drive", "config_id" => "12"}
    }
    |> Map.merge(attrs)
  end

  test "dispatches datasource update_file action with a loaded record" do
    assert {:ok, %{status: "updated", record: %Record{id: "f1", name: "Renamed"}}} =
             UpdateDocument.run(
               %{record: record(), changes: %{name: "Renamed"}},
               %{
                 node_router: StubNodeRouter
               }
             )

    assert_received {:dispatch, :data_source_update_file, %Record{id: "f1"},
                     %{"name" => "Renamed"}, nil, _opts}
  end

  test "passes optional content fields and an explicit parent without listing" do
    {:ok, source} = Provenance.seal(record(), %{"provider" => "google_drive", "config_id" => 12})
    changes = %{content: "hello", parent_id: "p1", mime_type: "text/plain"}

    assert {:ok, %{record: ^source}} =
             UpdateDocument.run(%{record: source, changes: changes}, %{
               node_router: PathNodeRouter
             })

    assert_received {:data_source_update_file, %{record: ^source, params: params}, nil}
    assert params == %{"content" => "hello", "parent_id" => "p1", "mime_type" => "text/plain"}
    refute_received {:data_source_list_files, _, _}
  end

  test "dispatches a path update once with the trusted actor" do
    {:ok, source} = Provenance.seal(record(), %{"provider" => "google_drive", "config_id" => 12})
    actor = %{person_id: 123}

    assert {:ok, %{record: ^source}} =
             Jido.Exec.run(
               UpdateDocument,
               %{
                 record: source,
                 name: "Ignored top-level name",
                 changes: %{"name" => "Renamed", path: "/docs"}
               },
               %{node_router: PathNodeRouter, actor: actor},
               timeout: 0,
               max_retries: 0
             )

    assert_received {:data_source_update_file, %{record: ^source, params: params}, ^actor}
    assert params == %{"name" => "Renamed", "path" => "/docs"}
    refute_received {:data_source_get_file, _, _}
    refute_received {:data_source_list_files, _, _}
    refute_received {:data_source_update_file, _, _}
  end

  test "passes actor with the record dispatch" do
    assert {:ok, _} =
             UpdateDocument.run(
               %{record: record(), changes: %{name: "Renamed"}},
               %{node_router: StubNodeRouter, actor: %{provider: "bo"}}
             )

    assert_received {:dispatch, :data_source_update_file, %Record{id: "f1"},
                     %{"name" => "Renamed"}, %{provider: "bo"}, _opts}
  end

  test "passes event opts to the channels event" do
    assert {:ok, _} =
             UpdateDocument.run(%{record: record(), changes: %{name: "Renamed"}}, %{
               node_router: StubNodeRouter,
               event_opts: [data_source_bridge_module: StubBridge]
             })

    assert_received {:dispatch, :data_source_update_file, %Record{id: "f1"},
                     %{"name" => "Renamed"}, nil, opts}

    assert opts[:data_source_bridge_module] == StubBridge
  end

  test "rejects non-record input" do
    assert {:error, {:invalid_input, :expected_record}} =
             UpdateDocument.run(%{record: %{id: "f1"}}, %{})

    assert {:error, {:invalid_input, :expected_record}} =
             UpdateDocument.run(%{provider: "google_drive", document_id: "f1"}, %{})
  end

  test "rejects missing or non-map changes" do
    assert {:error, {:invalid_input, :expected_changes}} =
             UpdateDocument.run(%{record: record(), name: "Renamed"}, %{})

    assert {:error, {:invalid_input, :expected_changes}} =
             UpdateDocument.run(%{record: record(), changes: "Renamed"}, %{})
  end

  test "direct execution rejects conflicting destinations and malformed fields before dispatch" do
    {:ok, source} = Provenance.seal(record(), %{"provider" => "google_drive", "config_id" => 12})

    for {changes, expected} <- [
          {%{}, :changes_required},
          {%{path: "/", parent_id: "folder"}, :conflicting_destinations},
          {%{destination_record: record(), path: "/"}, :conflicting_destinations},
          {%{parent_id: ""}, :invalid_changes},
          {%{name: 123}, :invalid_changes},
          {%{path: Enum.join(List.duplicate("folder", 17), "/")}, :invalid_destination_path}
        ] do
      assert {:error, %{details: %{reason: ^expected, retry: false}}} =
               UpdateDocument.run(%{record: source, changes: changes}, %{
                 node_router: StubNodeRouter
               })

      refute_received {:dispatch, _, _, _, _, _}
    end
  end

  test "an update timeout returns a non-retryable uncertain outcome" do
    assert {:error, error} =
             UpdateDocument.run(%{record: record(), changes: %{name: "Renamed"}}, %{
               node_router: ErrorNodeRouter
             })

    assert error.details == %{reason: :update_outcome_uncertain, retry: false}
    assert Exception.message(error) =~ "Refresh before retrying"
  end

  test "returns a structured error for an unexpected update response" do
    assert {:error, error} =
             UpdateDocument.run(%{record: record(), changes: %{name: "Renamed"}}, %{
               node_router: UnexpectedNodeRouter
             })

    assert error.details == %{reason: :invalid_update_response, retry: false}
    assert Exception.message(error) =~ "invalid_update_response"
  end

  test "requires the updated record in the output schema" do
    assert {:error, _} = UpdateDocument.validate_output(%{status: "updated"})
  end

  property "provider IDs in plain maps cannot stand in for updated records" do
    check all(id <- string(:alphanumeric, min_length: 1, max_length: 32), max_runs: 20) do
      payload = %{status: "updated", record: %{"id" => id}}
      source = record(%{attributes: %{"update_response" => {:ok, payload}}})

      assert {:error, %{details: %{reason: :invalid_update_response, retry: false}}} =
               UpdateDocument.run(%{record: source, changes: %{name: "Renamed"}}, %{
                 node_router: UnexpectedNodeRouter
               })
    end
  end
end
