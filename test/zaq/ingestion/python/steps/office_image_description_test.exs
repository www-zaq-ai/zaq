defmodule Zaq.Ingestion.Python.Steps.OfficeImageDescriptionTest do
  use ExUnit.Case, async: true

  alias Zaq.Ingestion.Python.Steps.{DocxToMd, PptxToMd, XlsxToMd}
  alias Zaq.TestSupport.OpenAIStub

  @moduletag :real_python
  @moduletag capture_log: true
  @fixtures Path.expand("../../../../fixtures/office_images", __DIR__)
  @converters [{DocxToMd, "docx", 5}, {PptxToMd, "pptx", 6}, {XlsxToMd, "xlsx", 5}]
  @description "Embedded diagram says revenue rose 42 percent."
  @markdown_description "Embedded diagram says revenue rose 42 percent\\."

  setup do
    root = Path.join(System.tmp_dir!(), "office-wrapper-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  test "all Office wrappers describe unique assets, retain every occurrence and forward vision options",
       %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          {200, OpenAIStub.chat_completion(@description)}
        end,
        self()
      )

    parent = self()

    for {converter, extension, occurrences} <- @converters do
      output = Path.join(root, "described.#{extension}.md")
      report = output <> ".custom.json"

      assert {:ok, _} =
               converter.run(fixture(extension), output,
                 describe_images: true,
                 api_key: "office-test-key",
                 endpoint: endpoint,
                 model: "office-vision-model",
                 prompt: "Read every label in the diagram.",
                 system_prompt: "Return only document facts.",
                 request_timeout: 5,
                 clean: false,
                 report: report,
                 on_progress: &send(parent, {:progress, &1})
               )

      markdown = File.read!(output)
      assert length(:binary.matches(markdown, @markdown_description)) == occurrences
      refute markdown =~ "!["
      refute markdown =~ "data:image"

      outcome = report |> File.read!() |> Jason.decode!()
      assert outcome["status"] == "success"
      assert outcome["described_assets"] == 3
      assert outcome["described_occurrences"] == occurrences

      for _ <- 1..3 do
        assert_receive {:openai_request, "POST", "/v1/chat/completions", "", body}
        request = Jason.decode!(body)
        assert request["model"] == "office-vision-model"

        assert [%{"role" => "system", "content" => "Return only document facts."}, user] =
                 request["messages"]

        assert [%{"text" => "Read every label in the diagram."}, image] = user["content"]
        assert image["image_url"]["url"] =~ "data:image/png;base64,"
      end

      assert_receive {:progress,
                      %{"stage" => "image_to_text", "status" => "started", "total" => 3}}

      assert_receive {:progress, %{"stage" => "image_to_text", "status" => "completed"}}
    end
  end

  describe "system prompts from stdin" do
    setup do
      opts = [
        describe_images: true,
        api_key: "office-test-key",
        endpoint: "http://127.0.0.1:1/v1",
        system_prompt_file: "-"
      ]

      {:ok, opts: opts}
    end

    test "single-file conversion rejects stdin", %{root: root, opts: opts} do
      output = Path.join(root, "sample.md")

      for {converter, extension, _} <- @converters do
        assert {:error, :unsupported_prompt_stdin} =
                 converter.run(fixture(extension), output, opts)
      end
    end

    test "folder conversion rejects stdin", %{root: root, opts: opts} do
      input = Path.join(root, "input")
      File.mkdir_p!(input)

      for {converter, extension, _} <- @converters do
        File.cp!(fixture(extension), Path.join(input, "sample.#{extension}"))

        assert {:error, :unsupported_prompt_stdin} =
                 converter.run_folder(input, Path.join(root, "output"), opts)
      end
    end
  end

  test "folder conversion writes caller-selected reports for each format", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          {200, OpenAIStub.chat_completion(@description)}
        end,
        self()
      )

    for {converter, extension, _occurrences} <- @converters do
      input = Path.join(root, "input-#{extension}/nested")
      File.mkdir_p!(input)
      File.cp!(fixture(extension), Path.join(input, "sample.#{extension}"))
      output = Path.join(root, "output-#{extension}")
      reports = Path.join(root, "reports-#{extension}")

      assert {:ok, _} =
               converter.run_folder(Path.dirname(input), output,
                 describe_images: true,
                 api_key: "office-test-key",
                 endpoint: endpoint,
                 report_folder: reports
               )

      assert File.read!(Path.join(output, "nested/sample.md")) =~ @markdown_description
      report = Path.join(reports, "nested/sample.md.result.json")
      assert report |> File.read!() |> Jason.decode!() |> Map.fetch!("status") == "success"
    end
  end

  test "provider failures preserve existing Markdown and write failed reports", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          {401,
           %{"error" => %{"message" => "invalid credential", "type" => "authentication_error"}}}
        end,
        self()
      )

    for {converter, extension, _occurrences} <- @converters do
      output = Path.join(root, "failed.#{extension}.md")
      File.write!(output, "Previous complete result")

      assert {:error, %{exit_code: 1}} =
               converter.run(fixture(extension), output,
                 describe_images: true,
                 api_key: "invalid-test-key",
                 endpoint: endpoint,
                 request_timeout: 2
               )

      assert File.read!(output) == "Previous complete result"
      report = (output <> ".result.json") |> File.read!() |> Jason.decode!()
      assert report["status"] == "failed"
      assert report["markdown"] == nil
      assert Enum.all?(report["errors"], &(&1["code"] == "description_error"))
    end
  end

  test "description and extraction modes remain mutually exclusive", %{root: root} do
    assert {:error, %{exit_code: 2}} =
             DocxToMd.run(fixture("docx"), Path.join(root, "invalid.md"),
               describe_images: true,
               images_dir: Path.join(root, "images")
             )
  end

  test "request timeout reaches the provider and produces a failed report", %{root: root} do
    {_server, endpoint} =
      OpenAIStub.start!(
        fn _conn, _body ->
          Process.sleep(300)
          {200, OpenAIStub.chat_completion(@description)}
        end,
        self()
      )

    output = Path.join(root, "timeout.md")

    assert {:error, %{exit_code: 1}} =
             DocxToMd.run(fixture("docx"), output,
               describe_images: true,
               api_key: "office-test-key",
               endpoint: endpoint,
               request_timeout: 0.01
             )

    refute File.exists?(output)
    report = (output <> ".result.json") |> File.read!() |> Jason.decode!()
    assert report["status"] == "failed"
    assert Enum.all?(report["errors"], &(&1["code"] == "timeout"))
  end

  test "extraction-only options retain caller-owned images and omit descriptions", %{root: root} do
    output = Path.join(root, "extracted.md")
    images = Path.join(root, "assets")

    assert {:ok, _} = DocxToMd.run(fixture("docx"), output, images_dir: images)
    assert File.read!(output) =~ "!["
    assert length(File.ls!(images)) == 3
    manifest = (output <> ".images.json") |> File.read!() |> Jason.decode!()
    assert manifest["status"] == "success"
    assert length(manifest["occurrences"]) == 5
    refute File.exists?(output <> ".result.json")
  end

  defp fixture(extension), do: Path.join(@fixtures, "embedded-images.#{extension}")
end
