defmodule Zaq.Ingestion.OfficeDocumentConversionTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.Agent.PromptTemplate
  alias Zaq.Agent.Tools.Ingestion.ConvertDocumentToMarkdown
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Ingestion.{Api, Document, DocumentConversion, IngestJob}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  @moduletag :real_python
  @fixtures Path.expand("../../fixtures/office_images", __DIR__)
  @description "Revenue increased by 42 percent"

  defmodule IngestionRouter do
    import ExUnit.Assertions

    def dispatch(%Event{actor: actor, opts: opts, request: input} = event) do
      assert actor == %{person_id: "office-reader"}
      assert opts[:confidential]
      assert input.image_handling == "describe"
      Api.handle_event(event, opts[:action], %{})
    end
  end

  defmodule ReportConverter do
    def get(:zaq, :docx_to_md_module, _default), do: __MODULE__

    def run(path, output, opts) do
      report = Keyword.fetch!(opts, :report)
      File.write!(report, "converter report")
      opts[:on_progress].(%{"report" => report})

      case File.read!(path) do
        "success" ->
          File.write!(output, "converted Markdown")
          {:ok, output}

        "failure" ->
          {:error, :converter_failed}
      end
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "office-conversion-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  test "explicit transcribe mode takes precedence over the active vision template", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {200, OpenAIStub.chat_completion(@description)} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint
    })

    {:ok, _} =
      PromptTemplate.update(PromptTemplate.get_by_slug("image_to_text"), %{
        body: "Read the values in every embedded chart."
      })

    path = Path.join(root, "transcribe.docx")
    File.cp!(fixture("docx"), path)
    assert {:ok, _} = DocumentConversion.read_file(path, prompt_mode: "transcribe")

    assert_receive {:openai_request, "POST", "/v1/chat/completions", "", body}
    request = Jason.decode!(body)
    assert hd(hd(request["messages"])["content"])["text"] =~ "Exact visible text"
  end

  test "an explicit vision prompt takes precedence over transcribe mode", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {200, OpenAIStub.chat_completion(@description)} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint
    })

    path = Path.join(root, "custom-prompt.pptx")
    File.cp!(fixture("pptx"), path)
    prompt = "List the units shown on each axis."

    assert {:ok, _markdown} =
             DocumentConversion.read_file(path, prompt_mode: "transcribe", prompt: prompt)

    for _asset <- 1..3 do
      assert_receive {:openai_request, "POST", "/v1/chat/completions", "", body}
      request = Jason.decode!(body)
      assert hd(hd(request["messages"])["content"])["text"] == prompt
    end
  end

  test "ingestion uses stored vision credentials, endpoint, model, prompt and progress", %{
    root: root
  } do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer office-secret"]
          {200, OpenAIStub.chat_completion(@description)}
        end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint,
      model: "configured-office-vision"
    })

    {:ok, _} =
      PromptTemplate.update(PromptTemplate.get_by_slug("image_to_text"), %{
        body: "Read the values in every embedded chart."
      })

    parent = self()

    for extension <- ~w(docx pptx xlsx) do
      path = Path.join(root, "ingestion.#{extension}")
      File.cp!(fixture(extension), path)

      assert {:ok, markdown} =
               DocumentConversion.read_file(path, on_progress: &send(parent, {:progress, &1}))

      assert markdown =~ @description
      refute markdown =~ "!["
      refute markdown =~ "data:image"

      for _ <- 1..3 do
        assert_receive {:openai_request, "POST", "/v1/chat/completions", "", body}
        request = Jason.decode!(body)
        assert request["model"] == "configured-office-vision"

        assert hd(hd(request["messages"])["content"])["text"] ==
                 "Read the values in every embedded chart."
      end

      assert_receive {:progress, %{"stage" => "image_to_text", "status" => "completed"}}
    end
  end

  for outcome <- [:success, :failure] do
    @tag :office_report_preservation
    test "automatic Office conversion preserves a sibling report on #{outcome}", %{root: root} do
      response =
        case unquote(outcome) do
          :success -> {200, OpenAIStub.chat_completion(@description)}
          :failure -> {401, %{"error" => %{"message" => "Unauthorized"}}}
        end

      {_server, endpoint} = OpenAIStub.start!(fn _conn, _body -> response end, self())

      SystemConfigFixtures.seed_image_to_text_config(%{
        api_key: "office-secret",
        endpoint: endpoint
      })

      path = Path.join(root, "sales.xlsx")
      report = Path.join(root, "sales.md.result.json")
      File.cp!(fixture("xlsx"), path)
      original = Jason.encode!(%{"owner" => "caller"})
      File.write!(report, original)

      result = DocumentConversion.read_file(path, [])
      assert_received {:openai_request, "POST", "/v1/chat/completions", "", _}

      case unquote(outcome) do
        :success ->
          assert {:ok, markdown} = result
          assert markdown =~ @description

        :failure ->
          assert {:error, _} = result
      end

      assert File.read!(report) == original
    end
  end

  test "Office conversion cleans up its own reports on success and failure", %{root: root} do
    SystemConfigFixtures.seed_image_to_text_config(%{api_key: "office-secret"})

    opts = [
      config: ReportConverter,
      on_progress: &send(self(), &1)
    ]

    path = Path.join(root, "report.docx")
    File.write!(path, "success")
    assert {:ok, "converted Markdown"} = DocumentConversion.read_file(path, opts)
    assert_received %{"report" => successful_report}
    refute File.exists?(successful_report)

    File.write!(path, "failure")
    assert {:error, :converter_failed} = DocumentConversion.read_file(path, opts)
    assert_received %{"report" => failed_report}
    refute File.exists?(failed_report)

    assert successful_report != failed_report
  end

  test "Office errors only direct callers to reports they can still read", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {401, %{"error" => %{"message" => "invalid credential"}}} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{api_key: "invalid-key", endpoint: endpoint})

    path = Path.join(root, "failure.docx")
    report = Path.join(root, "requested-report.json")
    File.cp!(fixture("docx"), path)

    assert {:error, %{exit_code: code, output: requested}} =
             DocumentConversion.read_file(path, report: report)

    assert File.regular?(report)
    assert requested =~ "see #{report}: "

    assert {:error, %{exit_code: ^code, output: automatic}} =
             DocumentConversion.read_file(path, [])

    assert automatic =~ "image description failed"
    assert automatic =~ "invalid credential"
    refute automatic =~ "zaq-office-report-"
  end

  test "Office failure diagnostics omit the API key echoed by a provider", %{root: root} do
    key = "office-test-#{System.unique_integer([:positive])}"

    {_server, endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{key}"]
          {401, %{"error" => %{"message" => "invalid credential #{key}"}}}
        end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{api_key: key, endpoint: endpoint})
    path = Path.join(root, "rejected.docx")
    report = Path.join(root, "rejected.json")
    File.cp!(fixture("docx"), path)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        DocumentConversion.read_file(path, report: report)
      end)

    assert {:error, %{output: output}} = result
    assert output =~ "image description failed"
    assert output =~ "invalid credential [REDACTED]"
    assert output =~ "see #{report}: "
    assert File.regular?(report)
    assert_received {:openai_request, "POST", "/v1/chat/completions", "", _}
    refute output =~ key
    refute log =~ key
  end

  test "Office conversion retains an explicitly requested report", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {200, OpenAIStub.chat_completion(@description)} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint
    })

    path = Path.join(root, "requested-report.xlsx")
    report = Path.join(root, "requested-report.json")
    File.cp!(fixture("xlsx"), path)

    assert {:ok, markdown} = DocumentConversion.read_file(path, report: report)
    assert markdown =~ @description
    assert report |> File.read!() |> Jason.decode!() |> Map.fetch!("status") == "success"
  end

  test "automatic Office conversion skips vision when the provider has no API key", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body -> {200, OpenAIStub.chat_completion(@description)} end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{endpoint: endpoint})

    for extension <- ~w(docx pptx xlsx) do
      path = Path.join(root, "no-auth.#{extension}")
      File.cp!(fixture(extension), path)

      assert {:ok, markdown} = DocumentConversion.read_file(path, [])
      assert String.trim(markdown) != ""
      refute markdown =~ @description

      assert {:error, :image_description_unavailable} =
               DocumentConversion.read_file(path, describe_images: true)
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "serialized Action input describes all Office formats through the ingestion boundary" do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          {200, OpenAIStub.chat_completion(@description)}
        end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint
    })

    for extension <- ~w(docx pptx xlsx) do
      {:ok, record} = Provenance.seal(record(extension))
      params = %{record: record, image_handling: "describe"} |> Jason.encode!() |> Jason.decode!()

      assert {:ok, %{content: markdown, name: "embedded-images.md", source: source}} =
               Jido.Exec.run(ConvertDocumentToMarkdown, params, %{
                 actor: %{person_id: "office-reader"},
                 node_router: IngestionRouter
               })

      assert markdown =~ @description
      refute markdown =~ "!["
      assert source.record_id == record.id
      refute Repo.exists?(Document)
      refute Repo.exists?(IngestJob)
    end
  end

  test "standalone Office defaults and explicit ignore never call configured vision" do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          flunk("ignore mode must not send document images to vision")
        end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "office-secret",
      endpoint: endpoint
    })

    for extension <- ~w(docx pptx xlsx), mode <- [nil, "ignore"] do
      assert {:ok, %{content: markdown}} =
               DocumentConversion.convert(%{record: record(extension), image_handling: mode}, %{})

      refute markdown =~ "!["
      refute markdown =~ @description
    end

    refute_received {:openai_request, _, _, _, _}
  end

  test "strict description failures never return stale or partially described Markdown" do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          {401, %{"error" => %{"message" => "invalid credential"}}}
        end,
        self()
      )

    SystemConfigFixtures.seed_image_to_text_config(%{api_key: "invalid-key", endpoint: endpoint})

    for extension <- ~w(docx pptx xlsx) do
      assert {:error, :document_conversion_failed} =
               DocumentConversion.convert(
                 %{record: record(extension), image_handling: "describe"},
                 %{}
               )
    end
  end

  test "explicit image description requires credentials even for image-free Office files", %{
    root: root
  } do
    for {extension, name} <- [
          {"pptx", "pptx_text_slide.pptx"},
          {"xlsx", "xlsx_data_table.xlsx"}
        ] do
      source = Path.expand("../../fixtures/offline_conversion/#{name}", __DIR__)
      output = Path.join(root, "text.#{extension}")
      File.cp!(source, output)

      assert {:error, :image_description_unavailable} =
               DocumentConversion.read_file(output, describe_images: true)

      refute File.exists?(Path.rootname(output) <> ".md")
      refute_received {:openai_request, _, _, _, _}
    end
  end

  property "unsupported image modes fail before decoding arbitrary malformed Office input" do
    check all(
            extension <- member_of(~w(docx pptx xlsx)),
            mode <- string(:alphanumeric, min_length: 1),
            mode not in ["describe", "ignore"]
          ) do
      record = %Record{
        id: "malformed",
        kind: :file,
        name: "input.#{extension}",
        content: "***",
        attributes: %{"encoding" => "base64"}
      }

      assert {:error, :unsupported_image_handling} =
               DocumentConversion.prepare(record, mode, %{})
    end
  end

  defp fixture(extension), do: Path.join(@fixtures, "embedded-images.#{extension}")

  defp record(extension) do
    %Record{
      id: "office-#{extension}",
      kind: :file,
      name: "embedded-images.#{extension}",
      mime_type: MIME.type(extension),
      content: fixture(extension) |> File.read!() |> Base.encode64(),
      attributes: %{"encoding" => "base64"}
    }
  end
end
