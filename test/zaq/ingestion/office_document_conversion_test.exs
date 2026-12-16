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
      assert input.image_mode == :describe
      Api.handle_event(event, opts[:action], %{})
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "office-conversion-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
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
      assert {:ok, %{content: markdown}} = DocumentConversion.to_markdown(record(extension), mode)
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
               DocumentConversion.to_markdown(record(extension), "describe")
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
