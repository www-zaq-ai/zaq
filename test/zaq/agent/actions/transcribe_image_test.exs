defmodule Zaq.Agent.Actions.TranscribeImageTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Accounts.People
  alias Zaq.Agent.Actions.TranscribeImage
  alias Zaq.Agent.Executor
  alias Zaq.Agent.Tools.Registry
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Storage
  alias Zaq.System
  alias Zaq.System.ImageToTextConfig
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IntegrationAgent, OpenAIStub, ToolCallingLLMStub, TranscriptionFixture}
  alias Zaq.TestSupport.WorkflowReview

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
       )
  @jpeg Base.decode64!(
          "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
        )
  @gif87a Base.decode64!("R0lGODdhAQABAIABAAAAAP///ywAAAAAAQABAAACAkQBADs=")
  @gif89a Base.decode64!("R0lGODlhAQABAPAAAP///wAAACH5BAAAAAAALAAAAAABAAEAAAICRAEAOw==")
  @webp Base.decode64!("UklGRiQAAABXRUJQVlA4IBgAAAAwAQCdASoBAAEAAgA0JaQAA3AA/vuUAAA=")
  @prompt " Extract only visible text.\nPreserve line breaks. "
  @model "gpt-4.1-mini"

  defmodule SmallImageConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default), do: 67
    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  defmodule RaisingImageConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default),
      do: raise("PRIVATE_IMAGE_CONFIG_SENTINEL")

    def get(app, key, default), do: Application.get_env(app, key, default)
  end

  defmodule ExactImageLimitConfig do
    def get(:zaq, :message_trace_artifact_max_bytes, _default), do: 68
  end

  test "non-map input passes through pre-validation and is rejected by public execution" do
    input = :not_image_params

    assert {:ok, ^input} = TranscribeImage.on_before_validate_params(input)

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             Jido.Exec.run(TranscribeImage, input, %{})
  end

  test "an unexpected trusted config exception is sanitized" do
    assert {:error,
            %Jido.Action.Error.ExecutionFailureError{
              message: "image_transcription_request_failed",
              details: %{retry: false}
            } = error} =
             Jido.Exec.run(
               TranscribeImage,
               %{record: image_record(), prompt: @prompt},
               %{config: RaisingImageConfig}
             )

    refute inspect(error) =~ "PRIVATE_IMAGE_CONFIG_SENTINEL"
  end

  test "the registered tool redeems a lazy Record and sends the exact prompt and image" do
    configure_vision!("First line\nSecond line")
    {record, context} = TranscriptionFixture.disk_record!(@png, "note.png")

    assert {:ok, [tool]} = Registry.resolve_modules(["general.transcribe_image"])
    assert tool == TranscribeImage

    for input <- [
          Jason.decode!(Jason.encode!(record)),
          %{"materialization_handle" => record.materialization_handle}
        ] do
      assert {:ok, %{text: "First line\nSecond line"}} =
               Jido.Exec.run(tool, %{"record" => input, "prompt" => @prompt}, context)

      assert_received {:openai_request, "POST", "/v1/responses", "", body}

      assert %{
               "model" => @model,
               "input" => [
                 %{
                   "role" => "user",
                   "content" => [
                     %{"type" => "input_text", "text" => @prompt},
                     %{"type" => "input_image", "image_url" => data_url}
                   ]
                 }
               ]
             } = Jason.decode!(body)

      assert data_url == "data:image/png;base64,#{Base.encode64(@png)}"
    end
  end

  test "trusted binary and base64 Records work without a download" do
    configure_vision!("A small image")

    for record <- [
          image_record(),
          %{image_record() | content: Base.encode64(@png), attributes: %{"encoding" => "base64"}}
        ] do
      assert {:ok, %{text: "A small image"}} =
               Jido.Exec.run(
                 TranscribeImage,
                 %{record: record, prompt: "Describe the image"},
                 %{}
               )

      assert_received {:openai_request, "POST", "/v1/responses", "", body}
      assert body =~ Base.encode64(@png)
    end
  end

  test "sends each supported image format with its original bytes and MIME type" do
    configure_vision!("A small image")

    for {name, mime_type, bytes} <- [
          {"note.png", "image/png", @png},
          {"note.jpg", "image/jpeg", @jpeg},
          {"note-87a.gif", "image/gif", @gif87a},
          {"note-89a.gif", "image/gif", @gif89a},
          {"note.webp", "image/webp", @webp}
        ] do
      record = %{image_record() | name: name, mime_type: mime_type, content: bytes}

      assert {:ok, %{text: "A small image"}} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})

      assert_received {:openai_request, "POST", "/v1/responses", "", body}

      assert %{
               "input" => [
                 %{
                   "content" => [
                     %{"type" => "input_text", "text" => @prompt},
                     %{"type" => "input_image", "image_url" => data_url}
                   ]
                 }
               ]
             } = Jason.decode!(body)

      assert data_url == "data:#{mime_type};base64,#{Base.encode64(bytes)}"
    end
  end

  test "rejects mismatched and unsupported MIME types without requesting inference" do
    configure_vision!("Do not send")

    for mime_type <- ["image/jpeg", "image/svg+xml"] do
      record = %{image_record() | mime_type: mime_type}

      assert {:error, %{message: "image_transcription_image_invalid"}} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "an enabled agent can transcribe an attachment using its opaque handle alias" do
    configure_vision!("Sign says OPEN")
    {record, _context} = TranscriptionFixture.disk_record!(@png, "sign.png")
    {:ok, record} = Provenance.seal(record)
    person = grant_access(record)

    handler =
      ToolCallingLLMStub.handler(
        routes: [
          %{
            match: fn _ -> true end,
            tool: "transcribe_image",
            arguments: fn message ->
              [_, attachments] = String.split(message, "Attachments:\n", parts: 2)

              [metadata] =
                attachments |> String.split("\n\n[Input context:") |> hd() |> Jason.decode!()

              %{record: metadata, prompt: @prompt}
            end
          }
        ],
        final_response: "The sign says OPEN."
      )

    {_pid, endpoint} = OpenAIStub.start!(handler, self())
    scope = "image-tool-#{Ecto.UUID.generate()}"

    agent =
      IntegrationAgent.create!(endpoint, scope, "Transcribe the image", [
        "general.transcribe_image"
      ])

    incoming = %Incoming{
      content: "What does this sign say?",
      channel_id: scope,
      provider: :web,
      person: person,
      attachments: [record]
    }

    assert Executor.run(incoming, agent_id: to_string(agent.id), scope: scope).body ==
             "The sign says OPEN."

    assert_received {:llm_tool_result, "transcribe_image",
                     %{"ok" => true, "result" => %{"text" => "Sign says OPEN"}}}
  end

  test "a resumed workflow passes the saved image Record and prompt to the Action" do
    configure_vision!("A small image")
    {record, _context} = TranscriptionFixture.disk_record!(@png, "note.png")
    person = grant_access(record)
    original_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, original_router) end)

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Download and describe an image",
               status: "active",
               nodes: [
                 %{
                   name: "download",
                   type: "action",
                   module: "Zaq.Agent.Tools.DataSource.DownloadDocument",
                   index: 0,
                   params: %{}
                 },
                 %{
                   name: "approve_image",
                   type: "action",
                   module: "Zaq.Engine.Workflows.Steps.HumanInTheLoop",
                   index: 1,
                   params: %{}
                 },
                 %{
                   name: "describe",
                   type: "action",
                   module: "Zaq.Agent.Actions.TranscribeImage",
                   index: 2,
                   params: %{"prompt" => @prompt}
                 }
               ],
               edges: [
                 %{from: "download", to: "approve_image"},
                 %{
                   from: "approve_image",
                   to: "describe",
                   mapping: %{"record" => "download.record"}
                 }
               ]
             })

    event =
      Event.new(%{}, :engine, actor: %{person: %{id: person.id}})
      |> Map.put(:assigns, %{input: %{materialization_handle: record.materialization_handle}})

    assert {:ok, %{status: "waiting", id: run_id}} =
             Workflows.create_and_start_run(workflow, event)

    refute_received {:openai_request, _, _, _, _}

    assert {:ok, %{status: "deleted"}} =
             Storage.delete_document(
               %{"file_id" => record.id, "config_id" => record.attributes["config_id"]},
               skip_permissions: true
             )

    run = Workflows.get_run!(run_id)
    approval = Workflows.get_pending_approval(run_id)

    assert {:ok, %{status: "completed"}} =
             WorkflowReview.decide(run, approval, {:approve, %{}}, nil)

    assert %{status: "completed", results: %{"text" => "A small image"}, trace_events: []} =
             Workflows.get_step_run_by_name(run_id, "describe")

    assert_received {:openai_request, "POST", "/v1/responses", "", body}
    assert body =~ Base.encode64(@png)
    assert body =~ Jason.encode!(@prompt)
  end

  test "an anonymous caller cannot redeem a restricted Disk image" do
    configure_vision!("Do not disclose")
    {record, context} = TranscriptionFixture.disk_record!(@png, "private.png")

    assert {:error, %{message: "image_transcription_record_unavailable"}} =
             Jido.Exec.run(
               TranscribeImage,
               %{
                 record: %{materialization_handle: record.materialization_handle},
                 prompt: @prompt
               },
               Map.delete(context, :skip_permissions)
             )

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects serialized bytes, blank prompts, disguised files and malformed encoding" do
    configure_vision!("Do not send")

    for record <- [
          Jason.decode!(Jason.encode!(%{image_record() | content: Base.encode64(@png)})),
          %{image_record() | content: "not a PNG"},
          %{image_record() | content: "?", attributes: %{"encoding" => "base64"}}
        ] do
      assert {:error, _} =
               Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{})
    end

    assert {:error, %Jido.Action.Error.InvalidInputError{}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: " \n\t"}, %{})

    refute_received {:openai_request, _, _, _, _}
  end

  test "rejects decoded images above the configured byte limit" do
    configure_vision!("Do not send")

    record = %{
      image_record()
      | content: Base.encode64(@png),
        attributes: %{"encoding" => "base64"}
    }

    assert {:error, %{message: "image_transcription_image_invalid"}} =
             Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{
               config: SmallImageConfig
             })

    refute_received {:openai_request, _, _, _, _}
  end

  test "an oversized lazy Disk image is invalid without inference" do
    configure_vision!("Must not infer")
    {record, context} = TranscriptionFixture.disk_record!(@png, "oversize.png")

    assert byte_size(@png) == 68

    assert {:error,
            %Jido.Action.Error.ExecutionFailureError{
              message: "image_transcription_image_invalid",
              details: %{retry: false}
            }} =
             Jido.Exec.run(
               TranscribeImage,
               %{
                 record: %{materialization_handle: record.materialization_handle},
                 prompt: @prompt
               },
               Map.put(context, :config, SmallImageConfig)
             )

    refute_received {:openai_request, _, _, _, _}
  end

  test "accepts an image exactly at the configured byte limit" do
    configure_vision!("A small image")
    assert byte_size(@png) == 68
    encoded = Base.encode64(@png)
    record = %{image_record() | content: encoded, attributes: %{"encoding" => "base64"}}

    assert {:ok, %{text: "A small image"}} =
             Jido.Exec.run(TranscribeImage, %{record: record, prompt: @prompt}, %{
               config: ExactImageLimitConfig
             })

    assert_received {:openai_request, "POST", "/v1/responses", "", body}
    assert body =~ encoded
  end

  test "reports missing vision configuration before requesting the image" do
    assert {:error, %{message: "image_transcription_model_not_configured"}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})
  end

  test "provider failures are sanitized and are not retried" do
    start_vision(fn _, _ -> {503, %{error: %{message: "private provider detail"}}} end)

    assert {:error, %{message: "image_transcription_request_failed", details: %{retry: false}}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})

    assert_received {:openai_request, _, _, _, _}
    refute_received {:openai_request, _, _, _, _}
  end

  test "blank model output fails the Action" do
    configure_vision!("  \n")

    assert {:error, %{message: "image_transcription_response_invalid"}} =
             Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})
  end

  test "truncated text and model refusals fail the Action" do
    for {content, overrides} <- [
          {%{type: "output_text", text: "Partial text"},
           %{status: "incomplete", incomplete_details: %{reason: "max_output_tokens"}}},
          {%{type: "refusal", refusal: "Private refusal text"}, %{}}
        ] do
      start_vision(fn _, _ -> {200, vision_response(content, overrides)} end)

      assert {:error,
              %Jido.Action.Error.ExecutionFailureError{
                message: "image_transcription_response_invalid",
                details: details
              }} = Jido.Exec.run(TranscribeImage, %{record: image_record(), prompt: @prompt}, %{})

      assert details == %{retry: false}
      assert_received {:openai_request, _, _, _, _}
      refute_received {:openai_request, _, _, _, _}
    end
  end

  property "arbitrary paths cannot stand in for canonical image Records" do
    check all(path <- string(:printable, min_length: 1)) do
      assert {:error, %Jido.Action.Error.InvalidInputError{}} =
               Jido.Exec.run(TranscribeImage, %{record: "/#{path}.png", prompt: @prompt}, %{})
    end
  end

  defp image_record do
    %Record{id: "image", kind: :file, name: "note.png", mime_type: "image/png", content: @png}
  end

  defp grant_access(record) do
    {:ok, person} = People.create_person(%{full_name: "Image reader #{Ecto.UUID.generate()}"})

    {:ok, _} =
      Storage.grant_document_access(record.id, %{person_id: person.id, access_rights: ["read"]})

    person
  end

  defp configure_vision!(text) do
    start_vision(fn conn, _body ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-vision-key"]

      {200, vision_response(%{type: "output_text", text: text})}
    end)
  end

  defp vision_response(content, overrides \\ %{}) do
    Map.merge(
      %{
        id: "resp_image",
        model: @model,
        object: "response",
        status: "completed",
        output: [%{type: "message", role: "assistant", content: [content]}]
      },
      overrides
    )
  end

  defp start_vision(handler) do
    {_pid, endpoint} = OpenAIStub.start!(handler, self())

    credential =
      SystemConfigFixtures.ai_credential_fixture(%{
        provider: "openai",
        endpoint: endpoint,
        api_key: "test-vision-key"
      })

    changeset =
      ImageToTextConfig.changeset(%ImageToTextConfig{}, %{
        credential_id: credential.id,
        model: @model
      })

    assert {:ok, _} = System.save_image_to_text_config(changeset)
  end
end
