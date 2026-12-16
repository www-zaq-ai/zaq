defmodule Zaq.Agent.SheetFormattingFlowIntegrationTest do
  @moduledoc """
  Configured-agent and workflow formatting through real Channels and connector execution.
  Only LLM and Google HTTP are doubles. Runtime startup and connector transport
  settings require the existing synchronous, shared-sandbox fixture pattern.
  """
  use Zaq.DataCase, async: false

  alias Jido.Connect.Catalog
  alias Zaq.Agent.Executor
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Agent.Tools.Sheets.FormatSheetRange
  alias Zaq.Channels.JidoConnectBridge
  alias Zaq.Contracts.Record
  alias Zaq.Engine.{ChannelConfig, Connect, Workflows}
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows.StepRunner
  alias Zaq.Event
  alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, OpenAIStub, ToolCallingLLMStub}

  @tools ~w(data_source.create_sheet data_source.update_sheet_values data_source.format_sheet_range)
  @original_cell %{
    "userEnteredValue" => %{"formulaValue" => "=A1*2"},
    "userEnteredFormat" => %{
      "textFormat" => %{"bold" => true, "italic" => true, "fontFamily" => "Arial"},
      "numberFormat" => %{"type" => "NUMBER", "pattern" => "0.00"}
    }
  }

  setup tags do
    scope = "sheets-flow-#{Ecto.UUID.generate()}"

    state =
      start_supervised!(
        {Agent,
         fn -> %{cell: @original_cell, neighbor: @original_cell, values: nil, requests: []} end}
      )

    parent = self()

    handler = fn conn, body ->
      google_response(conn, body, state, parent, tags[:format_failure])
    end

    {child, endpoint} = OpenAIStub.server(handler, parent)
    start_supervised!(Supervisor.child_spec(child, id: :google_sheets_api))

    overrides = [
      {:zaq, :channels,
       Map.put(Application.get_env(:zaq, :channels, %{}), :google_drive, %{
         bridge: JidoConnectBridge
       })},
      {:zaq, :jido_connect_bridge_catalog_module, Catalog},
      {:zaq, :jido_connect_bridge_node_router_module, Zaq.NodeRouter},
      {:jido_connect_google_sheets, :google_sheets_api_base_url,
       String.replace_suffix(endpoint, "/v1", "")},
      {:jido_connect_google, :google_req_options, [retry: false]}
    ]

    for {app, key, value} <- overrides do
      original = Application.fetch_env(app, key)
      Application.put_env(app, key, value)

      on_exit(fn ->
        case original do
          {:ok, old} -> Application.put_env(app, key, old)
          :error -> Application.delete_env(app, key)
        end
      end)
    end

    config = sheets_config(scope)
    {:ok, scope: scope, config_id: to_string(config.id), state: state}
  end

  test "selected formatting and a follow-up preserve formulas and unmentioned styles", context do
    arguments = formatting_params(context, "s1", %{background_color: "#FFFF00", bold: false})
    followup = formatting_params(context, "s1", %{background_color: "#FF0000"})

    routes = [
      %{
        match: &String.contains?(&1, "highlight"),
        tool: "format_sheet_range",
        arguments: fn _ -> arguments end
      },
      %{
        match: &String.contains?(&1, "red instead"),
        tool: "format_sheet_range",
        arguments: fn _ -> followup end
      }
    ]

    {child, endpoint} =
      ToolCallingLLMStub.server(routes,
        max_interactions: 2,
        final_response: fn %{tool_result: result} ->
          "Formatting result: #{Jason.encode!(result)}"
        end
      )

    start_supervised!(child)

    agent =
      IntegrationAgent.create!(
        endpoint,
        context.scope,
        "Format the selected spreadsheet cells.",
        ["data_source.format_sheet_range"]
      )

    for {message, expected} <- [
          {"highlight Sheet1!B4 in s1", arguments},
          {"make that same B4 red instead", followup}
        ] do
      outgoing = ask(agent, context.scope, message)
      assert_received {:llm_tool_call, "format_sheet_range", called}
      assert called == Jason.decode!(Jason.encode!(expected))
      assert_received {:llm_tool_result, "format_sheet_range", result}
      assert result["ok"] == true, inspect(result)
      assert result["result"]["status"] == "formatted"
      assert result["result"]["record"]["id"] == "s1"
      assert result["result"]["record"]["content"] == nil
      assert outgoing.body == "Formatting result: #{Jason.encode!(result)}"
      assert outgoing.metadata.error == false
      refute Jason.encode!(result) =~ "test-sheets-token"
      await_agent(agent, context.scope, outgoing.body)
    end

    final = Agent.get(context.state, & &1)
    assert final.cell["userEnteredValue"] == @original_cell["userEnteredValue"]

    assert final.cell["userEnteredFormat"]["textFormat"] == %{
             "bold" => false,
             "italic" => true,
             "fontFamily" => "Arial"
           }

    assert final.cell["userEnteredFormat"]["numberFormat"] == %{
             "type" => "NUMBER",
             "pattern" => "0.00"
           }

    assert final.cell["userEnteredFormat"]["backgroundColorStyle"]["rgbColor"] == %{
             "red" => 1.0,
             "green" => 0.0,
             "blue" => 0.0
           }

    assert final.neighbor == @original_cell
    assert [first, second] = final.requests

    assert first["requests"] |> hd() |> get_in(["repeatCell", "fields"]) ==
             "userEnteredFormat.backgroundColorStyle,userEnteredFormat.textFormat.bold"

    assert second["requests"] |> hd() |> get_in(["repeatCell", "fields"]) ==
             "userEnteredFormat.backgroundColorStyle"

    refute_received {:llm_stub_error, _}
  end

  test "one user prompt creates, populates and formats using the returned spreadsheet id",
       context do
    run_composed_prompt(context, false)
  end

  @tag :format_failure
  test "one prompt retains created values and reports a later formatting error as partial success",
       context do
    run_composed_prompt(context, true)
  end

  test "unselected formatting is neither advertised nor executable", context do
    parent = self()

    handler = fn conn, body ->
      request = Jason.decode!(body)
      send(parent, {:advertised_tools, Enum.map(request["tools"], & &1["name"])})
      results = MultiAgentOpenAIStub.tool_results(body)

      sse =
        if results == [] do
          MultiAgentOpenAIStub.tool_call_sse(
            "format_sheet_range",
            formatting_params(context, "s1", %{bold: true})
          )
        else
          send(parent, {:unselected_result, results})
          MultiAgentOpenAIStub.text_sse("Formatting tool unavailable.", "gpt-4.1-mini")
        end

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse)
    end

    {child, endpoint} = OpenAIStub.server(handler, parent)
    start_supervised!(Supervisor.child_spec(child, id: :disabled_llm))

    agent =
      IntegrationAgent.create!(endpoint, context.scope, "Use selected tools only.", ["basic.noop"])

    outgoing = ask(agent, context.scope, "Format B4")
    assert outgoing.body == "Formatting tool unavailable."
    assert_received {:advertised_tools, names}
    refute "format_sheet_range" in names
    assert_received {:unselected_result, [%{output: output}]}
    assert output["ok"] == false
    assert Agent.get(context.state, & &1.requests) == []
    refute_received {:google_request, _, _, _}
    assert {:ok, []} = Registry.resolve_modules([])
    assert agent.enabled_tool_keys == ["basic.noop"]
  end

  test "workflow steps execute and persist the same formatting Action through the real connector",
       context do
    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{name: :workflow} = event -> event
      %Event{request: {:broadcast, "workflow:" <> _, {:run_created, _}}} = event -> event
      %Event{request: {:broadcast, "workflow_run:" <> _, {:step_updated, _}}} = event -> event
    end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: context.scope,
               status: "draft",
               steps: %{"nodes" => [], "edges" => []}
             })

    assert {:ok, run} =
             Workflows.create_run(workflow, %{
               "request" => nil,
               "trace_id" => Ecto.UUID.generate()
             })

    params =
      context
      |> formatting_params("s1", %{bold: false})
      |> Jason.encode!()
      |> Jason.decode!()
      |> Map.merge(%{
        wrapped_module: FormatSheetRange,
        run_id: run.id,
        step_name: "format",
        step_index: 0
      })

    assert {:ok, %{status: "formatted", record: %Record{kind: :spreadsheet}}} =
             StepRunner.run(params, %{})

    assert [step] = Workflows.list_step_runs(run.id)
    assert step.status == "completed"
    assert step.results["status"] == "formatted"
    assert step.results["record"]["id"] == "s1"
    assert step.results["record"]["attributes"]["range"] == "Sheet1!B4"
    assert step.results["record"]["attributes"]["applied_fields"] == ["bold"]
    assert Agent.get(context.state, & &1.cell["userEnteredFormat"]["textFormat"]["bold"]) == false
  end

  test "copy Exec preserves destination formulas, values, validation and column widths",
       context do
    state = copy_fixture()
    before_copy = Agent.get(state, & &1)

    assert {:ok, %{status: "formatted", record: %Record{content: nil} = record}} =
             Jido.Exec.run(FormatSheetRange, copying_params(context), %{})

    assert is_binary(record.provenance_ref)
    assert record.attributes["source_range"] == "'Q!''s'!A1:B1"
    assert record.attributes["range"] == "'sheet 1 copied'!A4:B4"
    assert record.attributes["applied_fields"] == ["format"]
    assert_preserved_copy(state, before_copy)
  end

  test "copy workflow steps persist the same Action result and source/destination ranges",
       context do
    state = copy_fixture()
    before_copy = Agent.get(state, & &1)

    stub(Zaq.NodeRouterMock, :dispatch, fn
      %Event{name: :workflow} = event -> event
      %Event{request: {:broadcast, "workflow:" <> _, {:run_created, _}}} = event -> event
      %Event{request: {:broadcast, "workflow_run:" <> _, {:step_updated, _}}} = event -> event
    end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: context.scope,
               status: "draft",
               steps: %{"nodes" => [], "edges" => []}
             })

    assert {:ok, run} =
             Workflows.create_run(workflow, %{
               "request" => nil,
               "trace_id" => Ecto.UUID.generate()
             })

    params =
      context
      |> copying_params()
      |> Jason.encode!()
      |> Jason.decode!()
      |> Map.merge(%{
        wrapped_module: FormatSheetRange,
        run_id: run.id,
        step_name: "copy-format",
        step_index: 0
      })

    assert {:ok, %{status: "formatted", record: %Record{content: nil}}} =
             StepRunner.run(params, %{})

    assert [step] = Workflows.list_step_runs(run.id)
    assert step.status == "completed"
    assert step.results["record"]["attributes"]["source_range"] == "'Q!''s'!A1:B1"
    assert step.results["record"]["attributes"]["range"] == "'sheet 1 copied'!A4:B4"
    assert step.results["record"]["content"] == nil
    assert_preserved_copy(state, before_copy)
  end

  test "malformed connection IDs cannot select the default connection", context do
    params = %{formatting_params(context, "s1", %{bold: true}) | config_id: "not-an-integer"}

    assert {:error, %Jido.Action.Error.InvalidInputError{message: message}} =
             Jido.Exec.run(FormatSheetRange, params, %{})

    assert message =~ "config_id"
    refute_received {:google_request, _, _, _}
  end

  test "omitting the connection ID permits the single enabled connection", context do
    params = formatting_params(context, "s1", %{bold: true}) |> Map.delete(:config_id)
    assert {:ok, %{status: "formatted"}} = Jido.Exec.run(FormatSheetRange, params, %{})
    assert_received {:google_request, "GET", "/v4/spreadsheets/s1", nil}
    assert_received {:google_request, "POST", "/v4/spreadsheets/s1:batchUpdate", _}
  end

  test "copy Exec rejects a provider that does not match the scoped configuration", context do
    assert {:error, _} =
             Jido.Exec.run(
               FormatSheetRange,
               %{copying_params(context) | provider: "sharepoint"},
               %{}
             )

    refute_received {:google_request, _, _, _}
  end

  defp copying_params(context) do
    %{
      provider: "google_drive",
      config_id: context.config_id,
      spreadsheet_id: "s1",
      source_range: "'Q!''s'!A1:B1",
      range: "'sheet 1 copied'!A4:B4"
    }
  end

  defp copy_fixture do
    state =
      start_supervised!(
        Supervisor.child_spec(
          {Agent,
           fn ->
             %{
               source: [
                 %{
                   "userEnteredValue" => %{"stringValue" => "Header"},
                   "userEnteredFormat" => %{"textFormat" => %{"bold" => true}},
                   "dataValidation" => %{"condition" => %{"type" => "TEXT_EQ"}}
                 },
                 %{
                   "userEnteredValue" => %{"numberValue" => 42},
                   "userEnteredFormat" => %{"numberFormat" => %{"type" => "CURRENCY"}}
                 }
               ],
               destination: [
                 Map.put(@original_cell, "dataValidation", %{"strict" => true}),
                 %{"userEnteredValue" => %{"stringValue" => "Keep me"}}
               ],
               neighbor: @original_cell,
               column_widths: %{0 => 120, 9 => 200},
               requests: []
             }
           end},
          id: :copy_cells
        )
      )

    {child, endpoint} = OpenAIStub.server(&copy_google_response(&1, &2, state), self())
    start_supervised!(Supervisor.child_spec(child, id: :copy_google_api))

    Application.put_env(
      :jido_connect_google_sheets,
      :google_sheets_api_base_url,
      String.replace_suffix(endpoint, "/v1", "")
    )

    state
  end

  defp copy_google_response(conn, body, state) do
    assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-sheets-token"]

    case {conn.method, conn.request_path} do
      {"GET", "/v4/spreadsheets/s1"} ->
        {200,
         %{
           "spreadsheetId" => "s1",
           "sheets" => [
             sheet_metadata(0, "Q!'s"),
             sheet_metadata(9, "sheet 1 copied")
           ]
         }}

      {"POST", "/v4/spreadsheets/s1:batchUpdate"} ->
        request = Jason.decode!(body)

        assert request["requests"] == [
                 %{
                   "copyPaste" => %{
                     "source" => %{
                       "sheetId" => 0,
                       "startRowIndex" => 0,
                       "endRowIndex" => 1,
                       "startColumnIndex" => 0,
                       "endColumnIndex" => 2
                     },
                     "destination" => %{
                       "sheetId" => 9,
                       "startRowIndex" => 3,
                       "endRowIndex" => 4,
                       "startColumnIndex" => 0,
                       "endColumnIndex" => 2
                     },
                     "pasteType" => "PASTE_FORMAT"
                   }
                 }
               ]

        Agent.update(state, &apply_format_copy(&1, request))

        {200, %{"spreadsheetId" => "s1", "replies" => [%{}]}}
    end
  end

  defp apply_format_copy(snapshot, request) do
    destination =
      Enum.zip_with(snapshot.source, snapshot.destination, fn source, destination ->
        Map.put(destination, "userEnteredFormat", source["userEnteredFormat"])
      end)

    %{snapshot | destination: destination, requests: snapshot.requests ++ [request]}
  end

  defp assert_preserved_copy(state, before_copy) do
    after_copy = Agent.get(state, & &1)
    assert after_copy.source == before_copy.source
    assert after_copy.neighbor == before_copy.neighbor
    assert after_copy.column_widths == before_copy.column_widths
    assert length(after_copy.requests) == 1

    for {source, before_cell, after_cell} <-
          Enum.zip([before_copy.source, before_copy.destination, after_copy.destination]) do
      assert after_cell["userEnteredFormat"] == source["userEnteredFormat"]
      assert after_cell["userEnteredValue"] == before_cell["userEnteredValue"]
      assert after_cell["dataValidation"] == before_cell["dataValidation"]
    end
  end

  defp run_composed_prompt(context, failure?) do
    parent = self()

    handler = fn conn, body ->
      message = MultiAgentOpenAIStub.latest_user_message(body)
      results = MultiAgentOpenAIStub.tool_results(body)
      send(parent, {:composed_turn, message, results})

      sse = composed_response(results, context)

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse)
    end

    {child, endpoint} = OpenAIStub.server(handler, parent)
    start_supervised!(Supervisor.child_spec(child, id: :composed_llm))

    agent =
      IntegrationAgent.create!(
        endpoint,
        context.scope,
        "Create, populate and style the requested report.",
        @tools
      )

    outgoing =
      ask(
        agent,
        context.scope,
        "Create a report, populate Sheet1!B4, and highlight it yellow in one request."
      )

    turns =
      for _ <- 1..4 do
        assert_received {:composed_turn, message, results}
        {message, results}
      end

    assert turns |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 1
    {_, results} = List.last(turns)
    assert Enum.map(results, & &1.call_id) == ["sheets-1", "sheets-2", "sheets-3"]
    [created, updated, formatted] = Enum.map(results, & &1.output)
    assert created["ok"] == true
    assert created["result"]["record"]["id"] == "created-1"
    assert updated["ok"] == true
    assert updated["result"]["record"]["id"] == "created-1"
    assert formatted["ok"] == not failure?

    if failure? do
      refute formatted["result"]["status"] == "formatted"
      assert outgoing.body == "Created and populated created-1; formatting failed."
      assert Agent.get(context.state, & &1.cell) == @original_cell
    else
      assert formatted["result"]["status"] == "formatted"
      assert outgoing.body == "Created, populated and formatted created-1."
    end

    assert outgoing.metadata.error == false
    assert Agent.get(context.state, & &1.values) == [["Report"]]
    assert_received {:google_request, "POST", "/v4/spreadsheets", _}
    assert_received {:google_request, "PUT", "/v4/spreadsheets/created-1/values/Sheet1%21B4", _}
    assert_received {:google_request, "POST", "/v4/spreadsheets/created-1:batchUpdate", _}
    for {_message, result} <- turns, do: refute(Jason.encode!(result) =~ "test-sheets-token")
  end

  defp composed_response([], context) do
    scripted_call(
      "create_sheet",
      %{provider: "google_drive", config_id: context.config_id, title: "Styled report"},
      1
    )
  end

  defp composed_response([%{output: created}], context) do
    scripted_call(
      "update_sheet_values",
      %{
        provider: "google_drive",
        config_id: context.config_id,
        spreadsheet_id: created["result"]["record"]["id"],
        range: "Sheet1!B4",
        values: [["Report"]]
      },
      2
    )
  end

  defp composed_response([%{output: created}, _], context) do
    scripted_call(
      "format_sheet_range",
      formatting_params(context, created["result"]["record"]["id"], %{background_color: "#FFFF00"}),
      3
    )
  end

  defp composed_response([_, _, %{output: formatted}], _context) do
    answer =
      if formatted["ok"],
        do: "Created, populated and formatted created-1.",
        else: "Created and populated created-1; formatting failed."

    MultiAgentOpenAIStub.text_sse(answer, "gpt-4.1-mini")
  end

  defp scripted_call(tool, params, index) do
    MultiAgentOpenAIStub.tool_call_sse(tool, params,
      call_id: "sheets-#{index}",
      fc_id: "fc-sheets-#{index}"
    )
  end

  defp ask(agent, scope, message) do
    incoming = %Incoming{content: message, channel_id: scope, provider: :web}

    Executor.run(incoming,
      agent_id: to_string(agent.id),
      scope: scope,
      event: Event.new(incoming, :agent, actor: %{kind: :anonymous, subject: scope})
    )
  end

  defp await_agent(agent, scope, answer) do
    pid = Jido.AgentServer.whereis(Jido.registry_name(Zaq.Agent.Jido), "#{agent.name}:#{scope}")

    assert {:ok, %{status: :completed, result: ^answer}} =
             Jido.AgentServer.await_completion(pid,
               status_path: [:__strategy__, :status],
               result_path: [:__strategy__, :result],
               timeout: 5_000
             )
  end

  defp formatting_params(context, id, format),
    do: %{
      provider: "google_drive",
      config_id: context.config_id,
      spreadsheet_id: id,
      range: "Sheet1!B4",
      format: format
    }

  defp sheets_config(scope) do
    {:ok, credential} =
      Connect.create_credential(%{
        name: scope,
        provider: "google_drive",
        auth_kind: "oauth2",
        request_format: "bearer",
        user_level: false,
        client_id: "test-client",
        client_secret: "test-secret",
        scopes: ["https://www.googleapis.com/auth/spreadsheets"]
      })

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: scope,
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{"connect" => %{"credential_id" => to_string(credential.id)}}
      })
      |> Repo.insert!()

    {:ok, _grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        auth_kind: "oauth2",
        resource_type: "data_source",
        resource_id: config.id,
        owner_type: "org",
        request_format: "bearer",
        status: "active",
        access_token: "test-sheets-token",
        refresh_token: "test-refresh",
        scopes: ["https://www.googleapis.com/auth/spreadsheets"],
        metadata: %{"auth_profile_id" => "user"}
      })

    config
  end

  defp google_response(conn, body, state, parent, failure?) do
    decoded = if body == "", do: nil, else: Jason.decode!(body)
    send(parent, {:google_request, conn.method, conn.request_path, decoded})
    assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-sheets-token"]

    case {conn.method, conn.request_path} do
      {"POST", "/v4/spreadsheets"} ->
        {200, %{"spreadsheetId" => "created-1", "properties" => %{"title" => "Styled report"}}}

      {"GET", "/v4/spreadsheets/" <> id} ->
        {200,
         %{
           "spreadsheetId" => id,
           "sheets" => [sheet_metadata(0, "Sheet1")]
         }}

      {"PUT", "/v4/spreadsheets/" <> _} ->
        Agent.update(state, &Map.put(&1, :values, decoded["values"]))

        {200,
         %{"spreadsheetId" => "created-1", "updatedRange" => "Sheet1!B4", "updatedCells" => 1}}

      {"POST", "/v4/spreadsheets/" <> target} ->
        google_batch_response(state, target, decoded, failure?)
    end
  end

  defp sheet_metadata(id, title) do
    %{
      "properties" => %{
        "sheetId" => id,
        "title" => title,
        "gridProperties" => %{"rowCount" => 1000, "columnCount" => 26}
      }
    }
  end

  defp google_batch_response(_state, _target, _decoded, true),
    do: {403, %{"error" => %{"message" => "Formatting denied"}}}

  defp google_batch_response(state, target, decoded, _failure) do
    Agent.update(state, fn snapshot ->
      cell = Enum.reduce(decoded["requests"], snapshot.cell, &apply_repeat_cell/2)
      %{snapshot | cell: cell, requests: snapshot.requests ++ [decoded]}
    end)

    {200,
     %{"spreadsheetId" => String.replace_suffix(target, ":batchUpdate", ""), "replies" => [%{}]}}
  end

  defp apply_repeat_cell(%{"repeatCell" => repeat}, cell) do
    assert repeat["range"] == %{
             "sheetId" => 0,
             "startRowIndex" => 3,
             "endRowIndex" => 4,
             "startColumnIndex" => 1,
             "endColumnIndex" => 2
           }

    Enum.reduce(String.split(repeat["fields"], ","), cell, fn mask, updated ->
      path = String.split(mask, ".")
      put_in(updated, Enum.map(path, &Access.key(&1, %{})), get_in(repeat["cell"], path))
    end)
  end
end
