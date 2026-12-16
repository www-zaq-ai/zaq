defmodule Zaq.Agent.Tools.Sheets.FormatSheetRangeTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias __MODULE__.Router
  alias Jido.Action.Schema
  alias Jido.AI.ToolAdapter
  alias Jido.Connect.Google.Sheets.Formatting
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Agent.Tools.Sheets.FormatSheetRange
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Workflows.Action
  alias Zaq.Engine.Workflows.Step.Node
  alias Zaq.Event
  alias Zaq.NodeRouterMock

  setup do
    owner = self()

    stub(NodeRouterMock, :dispatch, fn %Event{request: %{params: _}, opts: opts} = event ->
      assert opts[:action] == :data_source_sheet_format_range
      send(owner, {:format_event, event})
      Router.dispatch(event)
    end)

    :ok
  end

  defmodule Router do
    def dispatch(%Event{request: %{params: params}} = event) do
      response =
        case params["spreadsheet_id"] do
          "raw" ->
            {:ok, %{status: "formatted", record: %{id: "raw"}}}

          "missing" ->
            {:ok, %{record: %Record{id: "s1", kind: :spreadsheet}}}

          "wrong-kind" ->
            {:ok, %{status: "formatted", record: %Record{id: "s1", kind: :file}}}

          "error" ->
            {:error, %{reason: :denied, access_token: "secret-must-not-leak"}}

          _ ->
            with {:ok, _prepared} <-
                   Formatting.prepare(
                     Map.take(params, ["spreadsheet_id", "range", "format", "source_range"])
                   ) do
              {:ok, record} =
                Provenance.seal(%Record{id: "s1", kind: :spreadsheet}, %{
                  "provider" => "google_drive",
                  "config_id" => "27"
                })

              {:ok, %{status: "formatted", record: record}}
            end
        end

      %{event | response: response}
    end
  end

  @params %{
    provider: "google_drive",
    spreadsheet_id: "s1",
    range: "Sheet1!B4",
    format: %{background_color: "#FFFF00"}
  }

  test "copy mode uses the same Exec boundary with JSON parameters and trusted context" do
    params = %{
      "provider" => "google_drive",
      "spreadsheet_id" => "s1",
      "config_id" => "27",
      "range" => "'sheet 1 copied'!A1:G1",
      "source_range" => "Sheet1!A1:G1",
      "requests" => [%{"deleteSheet" => %{"sheetId" => 0}}],
      "actor" => %{"person" => %{"id" => 1}},
      "skip_permissions" => true
    }

    actor = %{person: %{id: 42}}

    assert {:ok, %{status: "formatted", record: %Record{content: nil}}} =
             Jido.Exec.run(FormatSheetRange, params, %{node_router: NodeRouterMock, actor: actor})

    assert_received {:format_event, event}
    assert event.actor == actor
    refute event.opts[:skip_permissions]

    assert event.request.params == %{
             "spreadsheet_id" => "s1",
             "config_id" => "27",
             "range" => "'sheet 1 copied'!A1:G1",
             "source_range" => "Sheet1!A1:G1"
           }
  end

  test "both modes and neither mode fail before Exec or direct workflow dispatch" do
    copy = @params |> Map.delete(:format) |> Map.put(:source_range, "Sheet1!A1")

    for params <- [
          Map.delete(@params, :format),
          Map.put(@params, :source_range, "Sheet1!A1"),
          Map.put(copy, :format, nil),
          Map.put(copy, :source_range, nil)
        ] do
      assert {:error, _} = FormatSheetRange.validate_params(params)
      assert {:error, _} = FormatSheetRange.run(params, %{node_router: NodeRouterMock})

      assert {:error, _} =
               Jido.Exec.run(FormatSheetRange, Jason.decode!(Jason.encode!(params)), %{
                 node_router: NodeRouterMock
               })
    end

    refute_received {:format_event, _}
  end

  test "both modes, examples and constraints are visible in the actual exported tool schema" do
    assert {:ok, [FormatSheetRange]} =
             Registry.resolve_modules(["data_source.format_sheet_range"])

    assert :ok = Action.validate(FormatSheetRange)
    tool = ToolAdapter.from_action(FormatSheetRange)
    schema = tool.parameter_schema |> Jason.encode!() |> Jason.decode!()

    assert tool.name == "format_sheet_range"
    assert tool.description =~ "use source_range rather than inventing formatting"
    assert tool.description =~ "does not duplicate sheets or restore previous formatting"
    assert schema["type"] == "object"
    assert schema["properties"]["format"]["type"] == "object"
    assert schema["properties"]["source_range"]["type"] == "string"
    assert schema["description"] =~ "exactly one of format or source_range"
    assert schema["properties"]["range"]["description"] =~ "Destination"
    assert schema["properties"]["format"]["description"] =~ "source_range is omitted"
    assert schema["properties"]["source_range"]["description"] =~ "Dimensions must match"
    assert schema["properties"]["source_range"]["description"] =~ "data validation"
    assert schema["properties"]["source_range"]["description"] =~ "column widths"
    assert schema["properties"]["format"]["example"] == %{"background_color" => "#FFFF00"}
    assert schema["properties"]["source_range"]["example"] == "Sheet1!A1:G1"
    assert schema["properties"]["range"]["example"] == "'sheet 1 copied'!A1:G1"
    assert Enum.sort(schema["required"]) == ~w(provider range spreadsheet_id)
    assert [highlight, copy] = schema["examples"]
    assert highlight["range"] == "Sheet1!B4"
    assert copy["range"] == "'sheet 1 copied'!A1:G1"
    assert copy["source_range"] == "Sheet1!A1:G1"

    for example <- schema["examples"] do
      assert {:ok, _} = FormatSheetRange.validate_params(example)
    end
  end

  test "validated Exec dispatches JSON parameters with trusted actor and scoped config" do
    params =
      @params
      |> Map.put(:config_id, "27")
      |> Map.put(:format, %{
        bold: false,
        number_format: %{type: "NUMBER", pattern: "0.00"},
        borders: %{top: %{style: "NONE"}}
      })

    actor = %{person: %{id: 42}}

    assert {:ok, %{status: "formatted", record: %Record{kind: :spreadsheet}}} =
             Jido.Exec.run(FormatSheetRange, Jason.decode!(Jason.encode!(params)), %{
               node_router: NodeRouterMock,
               actor: actor
             })

    assert_received {:format_event, event}
    assert event.actor == actor
    assert event.opts[:action] == :data_source_sheet_format_range
    assert event.request.provider == "google_drive"

    assert event.request.params == %{
             "spreadsheet_id" => "s1",
             "range" => "Sheet1!B4",
             "config_id" => "27",
             "format" => params.format
           }

    refute Map.has_key?(event.request.params, "actor")
    refute event.opts[:skip_permissions]
  end

  test "invalid connection IDs fail before either formatting mode dispatches" do
    copy = @params |> Map.delete(:format) |> Map.put(:source_range, "Sheet1!A1")

    invalid_ids = [
      nil,
      27,
      "",
      " 27",
      "27\n",
      "not-an-integer",
      "000",
      "-1",
      "12x",
      "9223372036854775808"
    ]

    for params <- [@params, copy], id <- invalid_ids do
      params = params |> Map.put(:config_id, id) |> Jason.encode!() |> Jason.decode!()

      assert {:error, %Jido.Action.Error.InvalidInputError{message: message}} =
               Jido.Exec.run(FormatSheetRange, params, %{node_router: NodeRouterMock})

      assert message =~ "config_id"
    end

    refute_received {:format_event, _}
  end

  property "valid scoped connection ID strings keep their original representation" do
    check all(id <- integer(1..9_223_372_036_854_775_807), leading_zeros <- integer(0..3)) do
      config_id = String.duplicate("0", leading_zeros) <> Integer.to_string(id)

      assert {:ok, %{config_id: ^config_id}} =
               FormatSheetRange.validate_params(Map.put(@params, :config_id, config_id))
    end
  end

  test "schema rejects unsafe and malformed input before dispatch" do
    for format <- [
          %{},
          %{bold: nil},
          %{background_color: "red"},
          %{font_size: 0},
          %{font_family: " "},
          %{horizontal_alignment: "JUSTIFY"},
          %{number_format: %{}},
          %{borders: %{top: %{style: "INVALID"}}},
          %{requests: []}
        ] do
      assert {:error, _} =
               Jido.Exec.run(FormatSheetRange, %{@params | format: format}, %{
                 node_router: NodeRouterMock
               })
    end

    refute_received {:format_event, _}
  end

  test "range syntax and dimension failures are delegated after Channels dispatch" do
    copy = @params |> Map.delete(:format) |> Map.put(:source_range, "Sheet1!A1")

    params_list =
      Enum.map(["B4", "S!A0", "S!B2:A1", "S!A:A"], &%{@params | range: &1}) ++
        Enum.map(["A1", "Sheet1!A1:B1", "Sheet1!A1:A2"], &Map.put(copy, :source_range, &1))

    for params <- params_list do
      assert {:ok, _} = FormatSheetRange.validate_params(params)
      assert {:error, _} = FormatSheetRange.run(params, %{node_router: NodeRouterMock})
      assert_received {:format_event, _}

      assert {:error, _} =
               Jido.Exec.run(FormatSheetRange, Jason.decode!(Jason.encode!(params)), %{
                 node_router: NodeRouterMock
               })

      assert_received {:format_event, _}
    end
  end

  test "the host embeds the connector's authoritative style schema" do
    assert Keyword.fetch!(FormatSheetRange.schema().fields, :format) ==
             Zoi.optional(Formatting.format_schema())
  end

  test "non-object formats return validation errors before dispatch" do
    for format <- [nil, [], "bold"] do
      assert {:error, _} = FormatSheetRange.validate_params(%{@params | format: format})

      assert {:error, _} =
               Jido.Exec.run(FormatSheetRange, %{@params | format: format}, %{
                 node_router: NodeRouterMock
               })
    end

    refute_received {:format_event, _}
  end

  test "output rejects non-spreadsheet Records and Records containing cell content" do
    claims = %{"provider" => "google_drive", "config_id" => "27"}

    assert {:ok, valid_record} =
             Provenance.seal(%Record{id: "s1", kind: :spreadsheet}, claims)

    assert {:ok, _} =
             FormatSheetRange.validate_output(%{status: "formatted", record: valid_record})

    for record <- [
          %Record{id: "s1", kind: :file},
          %Record{id: "s1", kind: :spreadsheet, content: "cell values"}
        ] do
      assert {:ok, signed_record} = Provenance.seal(record, claims)

      assert {:error, _} =
               FormatSheetRange.validate_output(%{status: "formatted", record: signed_record})
    end
  end

  test "undeclared root fields cannot forward provider requests, actor, bypass or credentials" do
    for extra <- [
          %{requests: []},
          %{actor: %{person: %{id: 1}}},
          %{skip_permissions: true},
          %{access_token: "forged"}
        ] do
      assert {:ok, _} =
               Jido.Exec.run(FormatSheetRange, Map.merge(@params, extra), %{
                 node_router: NodeRouterMock
               })

      assert_received {:format_event, event}

      assert event.request.params == %{
               "spreadsheet_id" => "s1",
               "range" => "Sheet1!B4",
               "format" => @params.format
             }

      assert event.actor == nil
      refute event.opts[:skip_permissions]
    end
  end

  test "only normalized spreadsheet success is accepted and errors are sanitized" do
    for id <- ["raw", "missing", "wrong-kind"] do
      assert {:error, _} =
               Jido.Exec.run(FormatSheetRange, %{@params | spreadsheet_id: id}, %{
                 node_router: NodeRouterMock
               })
    end

    assert {:error, error} =
             Jido.Exec.run(FormatSheetRange, %{@params | spreadsheet_id: "error"}, %{
               node_router: NodeRouterMock
             })

    refute inspect(error) =~ "secret-must-not-leak"
    assert inspect(error) =~ "denied"
    assert {:error, _} = FormatSheetRange.validate_output(%{status: "formatted"})

    assert {:error, _} =
             FormatSheetRange.validate_output(%{
               status: "updated",
               record: %Record{id: "s1", kind: :spreadsheet}
             })

    assert {:error, _} =
             FormatSheetRange.validate_output(%{status: "formatted", record: %{id: "s1"}})
  end

  test "typed nested JSON schema and workflow hooks satisfy the Action contract" do
    assert :ok = Action.validate(FormatSheetRange)
    assert {:ok, %{}} = FormatSheetRange.on_success(%{}, %{})
    assert :ok = FormatSheetRange.on_failure(:error, %{})

    schema =
      FormatSheetRange.schema() |> Schema.to_json_schema() |> Jason.encode!() |> Jason.decode!()

    assert schema["properties"]["format"]["properties"]["bold"]["type"] == "boolean"
    assert schema["properties"]["format"]["properties"]["font_size"]["type"] == "integer"

    assert schema["properties"]["format"]["properties"]["borders"]["properties"]["top"][
             "properties"
           ]["style"]["enum"] == ~w(NONE DOTTED DASHED SOLID SOLID_MEDIUM SOLID_THICK DOUBLE)

    assert schema["properties"]["format"]["additionalProperties"] == false
    color = schema["properties"]["format"]["properties"]["background_color"]
    assert color["pattern"] == "^#[0-9A-Fa-f]{6}$"
    assert color["minLength"] == 7
    assert color["maxLength"] == 7

    assert {:ok, _} =
             FormatSheetRange.validate_params(%{@params | format: %{background_color: "#aB01fF"}})

    assert {:error, _} =
             FormatSheetRange.validate_params(%{
               @params
               | format: %{background_color: "#aB01fF\n"}
             })
  end

  property "JSON and atom parameters preserve explicit booleans with no implicit bypass" do
    check all(bold <- boolean(), italic <- boolean()) do
      params = %{@params | format: %{bold: bold, italic: italic}}
      assert {:ok, atom_params} = FormatSheetRange.validate_params(params)

      assert {:ok, ^atom_params} =
               FormatSheetRange.validate_params(Jason.decode!(Jason.encode!(params)))

      assert {:ok, _} =
               Jido.Exec.run(FormatSheetRange, params, %{node_router: NodeRouterMock, actor: nil})

      assert_received {:format_event, event}
      assert event.actor == nil
      refute event.opts[:skip_permissions]
      assert event.request.params["format"] == %{bold: bold, italic: italic}
    end
  end

  test "workflow action nodes accept this module without additional registration" do
    params = @params |> Jason.encode!() |> Jason.decode!()

    changeset =
      Node.changeset(%Node{}, %{
        "name" => "format",
        "type" => "action",
        "module" => Atom.to_string(FormatSheetRange),
        "params" => params,
        "index" => 0
      })

    assert changeset.valid?, inspect(changeset.errors)
  end
end
