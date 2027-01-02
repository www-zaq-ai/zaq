defmodule Zaq.Engine.Workflows.TranscriptionIntegrationTest do
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Agent.ServerManager
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Storage
  alias Zaq.TestSupport.{IntegrationAgent, MultiAgentOpenAIStub, TranscriptionFixture}
  alias Zaq.TestSupport.WorkflowReview

  @fixture "test/support/fixtures/workflows/transcribe_audio_help_me.json"

  setup do
    original = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, original) end)
    :ok
  end

  test "two-step workflow snapshots its Record and hands transcript text to HelpMe" do
    owner = self()

    credential =
      TranscriptionFixture.configure!(
        fn conn, body ->
          case conn.request_path do
            "/v1/audio/transcriptions" ->
              {200, %{text: "Explain how I reset my password"}}

            "/v1/responses" ->
              assert body =~ "Explain how I reset my password"
              refute body =~ "ftypM4A"
              send(owner, :help_me_received_transcript)
              {200, MultiAgentOpenAIStub.text_sse("Use the reset password link.", "gpt-4.1-mini")}
          end
        end,
        self()
      )

    scope = "workflow-transcription-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!(credential.endpoint, scope, "HelpMe: help the user", [])
    on_exit(fn -> ServerManager.stop_server(agent) end)
    {:ok, workflow} = Workflows.create_workflow(definition(agent.id))
    {record, _context} = TranscriptionFixture.disk_record!()
    source_event = source_event(record)
    assert {:ok, pending} = Workflows.create_run(workflow, source_event)
    persisted = Workflows.get_run!(pending.id)
    assert persisted.steps_snapshot["nodes"] |> length() == 2

    assert {:ok, run} = Workflows.start_run(persisted)
    assert run.status == "completed"
    assert_received :help_me_received_transcript

    assert %{status: "completed", results: %{"text" => "Explain how I reset my password"}} =
             Workflows.get_step_run_by_name(run.id, "transcribe")

    assert %{status: "completed", results: %{"output" => "Use the reset password link."}} =
             Workflows.get_step_run_by_name(run.id, "help_me")
  end

  test "transcription reuses a workflow download's materialized Record" do
    TranscriptionFixture.configure!(fn _, _ -> {200, %{text: "Voice note"}} end, self())
    {record, _context} = TranscriptionFixture.disk_record!()
    [transcribe | _] = (@fixture |> File.read!() |> Jason.decode!())["nodes"]

    download = %{
      "name" => "download",
      "type" => "action",
      "module" => "Zaq.Agent.Tools.DataSource.DownloadDocument",
      "index" => 0,
      "params" => %{}
    }

    {:ok, workflow} =
      Workflows.create_workflow(%{
        "name" => "Download and transcribe",
        "status" => "active",
        "nodes" => [download, %{transcribe | "index" => 1}],
        "edges" => [
          %{
            "from" => "download",
            "to" => "transcribe",
            "mapping" => %{"record" => "download.record"}
          }
        ]
      })

    event = %{
      source_event(record)
      | assigns: %{input: %{materialization_handle: record.materialization_handle}}
    }

    assert {:ok, run} = Workflows.create_and_start_run(workflow, event)
    assert run.status == "completed"

    assert %{status: "completed", results: %{"text" => "Voice note"}, trace_events: []} =
             Workflows.get_step_run_by_name(run.id, "transcribe")

    assert_received {:openai_request, "POST", "/v1/audio/transcriptions", "", _}
    refute_received {:openai_request, _, _, _, _}
  end

  test "approval-backed resume transcribes the saved download after its source is deleted" do
    TranscriptionFixture.configure!(fn _, _ -> {200, %{text: "Saved voice note"}} end, self())
    audio = <<0, 0, 0, 20, "ftypM4A original recording">>
    {record, _context} = TranscriptionFixture.disk_record!(audio)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Approve and transcribe a download",
        status: "active",
        nodes: [
          %{
            name: "download",
            type: "action",
            module: "Zaq.Agent.Tools.DataSource.DownloadDocument",
            index: 0,
            params: %{}
          },
          approval_node("approve_download", 1),
          %{
            name: "transcribe",
            type: "action",
            module: "Zaq.Agent.Actions.TranscribeAudio",
            index: 2,
            params: %{}
          },
          approval_node("approve_transcript", 3)
        ],
        edges: [
          %{from: "download", to: "approve_download"},
          %{
            from: "approve_download",
            to: "transcribe",
            mapping: %{"record" => "download.record"}
          },
          %{from: "transcribe", to: "approve_transcript"}
        ]
      })

    event = %{
      source_event(record)
      | assigns: %{input: %{materialization_handle: record.materialization_handle}}
    }

    assert {:ok, %{status: "waiting", id: run_id}} =
             Workflows.create_and_start_run(workflow, event)

    assert %{status: "completed", id: download_id} =
             Workflows.get_step_run_by_name(run_id, "download")

    refute_received {:openai_request, _, _, _, _}

    assert {:ok, %{status: "deleted"}} =
             Storage.delete_document(
               %{"file_id" => record.id, "config_id" => record.attributes["config_id"]},
               skip_permissions: true
             )

    assert {:ok, %{status: "waiting"}} = approve_pending_step(run_id)

    assert %{
             id: transcribe_id,
             status: "completed",
             results: %{"text" => "Saved voice note"},
             trace_events: []
           } =
             Workflows.get_step_run_by_name(run_id, "transcribe")

    assert_received {:openai_request, "POST", "/v1/audio/transcriptions", "", body}
    assert body =~ audio
    assert {:ok, %{status: "completed"}} = approve_pending_step(run_id)
    assert %{id: ^download_id} = Workflows.get_step_run_by_name(run_id, "download")
    assert %{id: ^transcribe_id} = Workflows.get_step_run_by_name(run_id, "transcribe")
    refute_received {:openai_request, _, _, _, _}
  end

  test "failed transcription is audited and never invokes HelpMe" do
    credential =
      TranscriptionFixture.configure!(
        fn _conn, _body -> {401, %{error: %{message: "PRIVATE"}}} end,
        self()
      )

    scope = "failed-transcription-#{Ecto.UUID.generate()}"
    agent = IntegrationAgent.create!(credential.endpoint, scope, "HelpMe: help the user", [])
    {:ok, workflow} = Workflows.create_workflow(definition(agent.id))
    {record, _context} = TranscriptionFixture.disk_record!()

    assert {:ok, run} = Workflows.create_and_start_run(workflow, source_event(record))
    assert run.status == "failed"
    assert %{status: "failed"} = Workflows.get_step_run_by_name(run.id, "transcribe")
    assert Workflows.get_step_run_by_name(run.id, "help_me") == nil
    refute_received {:openai_request, "POST", "/v1/responses", _, _}
  end

  defp approval_node(name, index) do
    %{
      name: name,
      type: "action",
      module: "Zaq.Engine.Workflows.Steps.HumanInTheLoop",
      index: index,
      params: %{}
    }
  end

  defp approve_pending_step(run_id) do
    run = Workflows.get_run!(run_id)
    approval = Workflows.get_pending_approval(run_id)
    WorkflowReview.decide(run, approval, {:approve, %{}}, nil)
  end

  defp definition(agent_id) do
    fixture = @fixture |> File.read!() |> Jason.decode!()
    [transcribe, help_me] = fixture["nodes"]
    help_me = put_in(help_me, ["params", "agent_id"], agent_id)
    %{fixture | "nodes" => [transcribe, help_me]}
  end

  defp source_event(record) do
    {:ok, person} = People.create_person(%{full_name: "Workflow reader #{Ecto.UUID.generate()}"})

    {:ok, _} =
      Storage.grant_document_access(record.id, %{person_id: person.id, access_rights: ["read"]})

    Event.new(%{}, :engine, actor: %{person: %{id: person.id}})
    |> Map.put(:assigns, %{input: %{record: record}})
  end
end
