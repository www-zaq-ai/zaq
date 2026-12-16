defmodule Zaq.Agent.Tools.DataSource.ListDocumentsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Jido.Action.Schema
  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Event

  defmodule StubNodeRouter do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:ok, %{records: [%{"id" => "d1"}]}}}
    end
  end

  defmodule StubNodeRouterOkPayload do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts} = event) do
      test_pid = get_in(event.actor, [:test_pid]) || self()
      send(test_pid, {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:ok, %{status: "ok", source: "gdrive"}}}
    end
  end

  defmodule StubNodeRouterError do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: {:error, :unauthorized}}
    end
  end

  defmodule StubNodeRouterTimeout do
    def dispatch(%Event{request: %{provider: "google_drive", params: params}, opts: opts}) do
      send(self(), {:dispatch, opts[:action], params})

      %{Event.new(%{}, :channels) | response: :timeout}
    end
  end

  test "dispatches datasource list_files action and adds count" do
    assert {:error, _} = ListDocuments.validate_params(%{provider: "google_drive"})
    assert {:ok, _} = ListDocuments.validate_params(%{provider: "google_drive", path: "/"})
    refute Keyword.has_key?(ListDocuments.schema(), :skip_permissions)

    assert {:ok, %{records: [%{"id" => "d1"}], count: 1}} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouter
             })

    assert_received {:dispatch, :data_source_list_files, %{"path" => "/docs"}}
  end

  test "passes config_id when present" do
    assert {:ok, _} =
             ListDocuments.run(
               %{provider: "google_drive", path: "/docs", config_id: "9"},
               %{node_router: StubNodeRouter}
             )

    assert_received {:dispatch, :data_source_list_files, %{"path" => "/docs", "config_id" => "9"}}

    assert {:ok, _} =
             ListDocuments.run(
               %{provider: "google_drive", path: "/docs", config_id: "9", cursor: "next-page"},
               %{node_router: StubNodeRouter}
             )

    assert_received {:dispatch, :data_source_list_files,
                     %{"config_id" => "9", "path" => "/docs", "page_token" => "next-page"}}
  end

  test "returns ok payload unchanged when records are absent" do
    result =
      ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
        node_router: StubNodeRouterOkPayload
      })

    assert {:ok, %{status: "ok", source: "gdrive"}} = result
    refute match?({:ok, %{count: _}}, result)
  end

  test "validated listing forwards only listing inputs and preserves false" do
    params = %{
      "provider" => "google_drive",
      "path" => "/docs",
      "config_id" => "9",
      "scope_id" => "source",
      "filters" => %{"all_drives" => false},
      "include_permissions" => false,
      "page_size" => 2,
      "cursor" => "next-page",
      "actor" => %{id: "forged"},
      "skip_permissions" => true,
      "query" => "trashed = true",
      "page_token" => "forged-token"
    }

    assert {:ok, %{status: "ok", source: "gdrive"}} =
             Jido.Exec.run(ListDocuments, params, validated_context())

    assert_received {:dispatch, :data_source_list_files, request}

    assert request == %{
             "path" => "/docs",
             "config_id" => "9",
             "scope_id" => "source",
             "filters" => %{"all_drives" => false},
             "include_permissions" => false,
             "page_size" => 2,
             "page_token" => "next-page"
           }
  end

  test "validated legacy listing leaves optional fields absent" do
    assert {:ok, %{status: "ok", source: "gdrive"}} =
             Jido.Exec.run(
               ListDocuments,
               %{provider: "google_drive", path: "/"},
               validated_context()
             )

    assert_received {:dispatch, :data_source_list_files, %{"path" => "/"}}
  end

  test "invalid listing inputs never dispatch" do
    context = validated_context()
    params = %{provider: "google_drive", path: "/"}

    for invalid <- [
          %{provider: "google_drive"},
          %{params | path: 42},
          %{params | path: ""},
          %{params | path: "  "},
          Map.put(params, :filters, []),
          Map.put(params, :include_permissions, "false"),
          Map.put(params, :page_size, 0),
          Map.put(params, :page_size, -1),
          Map.put(params, :page_size, "2"),
          Map.put(params, :cursor, 42)
        ] do
      assert {:error, _} = Jido.Exec.run(ListDocuments, invalid, context)
    end

    refute_received {:dispatch, _, _}
  end

  test "rejects explicit malformed configuration IDs before dispatch" do
    for key <- [:config_id, "config_id"],
        value <- [
          nil,
          "",
          " ",
          "not-an-integer",
          "23tail",
          "+23",
          "-23",
          "000",
          " 23 ",
          0,
          -1,
          9_223_372_036_854_775_808
        ] do
      params = %{:provider => "google_drive", :path => "/"} |> Map.put(key, value)
      assert {:error, _} = Jido.Exec.run(ListDocuments, params, validated_context())
    end

    refute_received {:dispatch, _, _}
  end

  property "positive decimal config IDs retain their integer or string representation" do
    check all(id <- integer(1..9_223_372_036_854_775_807), max_runs: 20) do
      for value <- [id, "00" <> Integer.to_string(id)] do
        params = %{"provider" => "google_drive", "path" => "/", "config_id" => value}
        assert {:ok, _} = Jido.Exec.run(ListDocuments, params, validated_context())
        assert_received {:dispatch, :data_source_list_files, %{"config_id" => ^value}}
      end
    end
  end

  test "workflow schemas expose listing inputs and page outputs" do
    input = Schema.to_json_schema(ListDocuments.schema())
    output_keys = Schema.known_keys(ListDocuments.output_schema())

    assert Enum.sort(input["required"]) == ["path", "provider"]
    assert %{"minimum" => 1} = input["properties"]["page_size"]
    assert %{"type" => "boolean"} = input["properties"]["include_permissions"]
    assert Map.has_key?(input["properties"], "cursor")

    for key <- ~w(count pagination records resource_type stats)a do
      assert key in output_keys
    end
  end

  property "validated requests translate opaque cursors without forwarding internal options" do
    check all(
            cursor <- string(:alphanumeric, min_length: 1, max_length: 64),
            bypass <- boolean()
          ) do
      params = %{
        "provider" => "google_drive",
        "path" => "/",
        "cursor" => cursor,
        "skip_permissions" => bypass,
        "event_opts" => [skip_permissions: bypass]
      }

      assert {:ok, _} =
               Jido.Exec.run(ListDocuments, params, validated_context())

      assert_received {:dispatch, :data_source_list_files, request}
      assert request == %{"path" => "/", "page_token" => cursor}
    end
  end

  defp validated_context do
    %{node_router: StubNodeRouterOkPayload, actor: %{test_pid: self()}}
  end

  test "formats explicit errors from the dispatcher" do
    assert {:error, message} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouterError
             })

    assert message == "Data source document listing failed: :unauthorized"
  end

  test "formats unexpected dispatcher responses" do
    assert {:error, message} =
             ListDocuments.run(%{provider: "google_drive", path: "/docs"}, %{
               node_router: StubNodeRouterTimeout
             })

    assert message == "Unexpected data source response: :timeout"
  end
end
