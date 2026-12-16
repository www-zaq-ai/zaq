defmodule Zaq.Ingestion.OfficeCredentialTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.Ingestion.DocumentConversion
  alias Zaq.Ingestion.Python.Steps.{DocxToMd, PptxToMd, XlsxToMd}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  @moduletag :real_python
  @fixture Path.expand("../../fixtures/office_images/embedded-images.docx", __DIR__)

  defmodule UnexpectedConverter do
    def get(:zaq, :docx_to_md_module, _default), do: __MODULE__
    def run(_path, _output, _opts \\ []), do: {:error, :converter_started}
  end

  test "required descriptions with a missing API key stop before Office conversion" do
    assert {:error, :image_description_unavailable} =
             DocumentConversion.read_file(@fixture,
               config: UnexpectedConverter,
               describe_images: true,
               require_image_descriptions: true,
               api_key: ""
             )
  end

  @tag :tmp_dir
  test "explicit Office description never sends the process credential to the selected endpoint",
       %{tmp_dir: tmp_dir} do
    previous = System.get_env("SCALEWAY_API_KEY")

    on_exit(fn ->
      if previous,
        do: System.put_env("SCALEWAY_API_KEY", previous),
        else: System.delete_env("SCALEWAY_API_KEY")
    end)

    System.put_env("SCALEWAY_API_KEY", "synthetic-process-key")
    parent = self()

    {_server, endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          if Plug.Conn.get_req_header(conn, "authorization") == ["Bearer synthetic-process-key"] do
            send(parent, :process_credential_received)
          end

          {401, %{"error" => %{"message" => "Unauthorized"}}}
        end,
        parent
      )

    path = Path.join(tmp_dir, "document.docx")
    File.cp!(@fixture, path)

    assert {:error, _} =
             DocumentConversion.read_file(path,
               describe_images: true,
               api_key: "",
               endpoint: endpoint
             )

    refute_received :process_credential_received
  end

  for entry <- [:read_file, :run, :run_folder] do
    @tag :tmp_dir
    test "#{entry} makes no request to an overridden endpoint without an explicit key", %{
      tmp_dir: root
    } do
      previous = System.get_env("SCALEWAY_API_KEY")

      on_exit(fn ->
        if previous,
          do: System.put_env("SCALEWAY_API_KEY", previous),
          else: System.delete_env("SCALEWAY_API_KEY")
      end)

      System.put_env("SCALEWAY_API_KEY", "synthetic-process-key")

      Zaq.SystemConfigFixtures.seed_image_to_text_config(%{
        api_key: "synthetic-stored-key",
        endpoint: "http://127.0.0.1:1/v1"
      })

      parent = self()

      {_server, endpoint} =
        OpenAIStub.start!(
          fn conn, _body ->
            source =
              case Plug.Conn.get_req_header(conn, "authorization") do
                ["Bearer synthetic-stored-key"] -> :stored
                ["Bearer synthetic-process-key"] -> :environment
                _ -> :other
              end

            send(parent, {:override_request, source})
            {401, %{"error" => %{"message" => "Unauthorized"}}}
          end,
          parent
        )

      input = Path.join(root, "input")
      File.mkdir_p!(input)
      path = Path.join(input, "document.docx")
      File.cp!(@fixture, path)
      opts = [describe_images: true, endpoint: endpoint]

      result =
        case unquote(entry) do
          :read_file -> DocumentConversion.read_file(path, opts)
          :run -> DocxToMd.run(path, Path.join(root, "output.md"), opts)
          :run_folder -> DocxToMd.run_folder(input, Path.join(root, "output"), opts)
        end

      refute_received {:override_request, _}
      assert {:error, :image_description_unavailable} = result
    end
  end

  @tag :tmp_dir
  test "optional Office vision skips an override without its own key", %{tmp_dir: root} do
    {_server, endpoint} = OpenAIStub.start!(fn _conn, _body -> {401, %{}} end, self())

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "synthetic-stored-key",
      endpoint: "http://127.0.0.1:1/v1"
    })

    path = Path.join(root, "document.docx")
    File.cp!(@fixture, path)

    assert {:ok, markdown} = DocumentConversion.read_file(path, endpoint: endpoint)
    assert String.trim(markdown) != ""
    refute_received {:openai_request, _, _, _, _}
  end

  @tag :tmp_dir
  test "the configured endpoint inherits its key and an override uses its own key", %{
    tmp_dir: root
  } do
    parent = self()

    {_server, configured_endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          send(
            parent,
            {:configured_authorization, Plug.Conn.get_req_header(conn, "authorization")}
          )

          {200, OpenAIStub.chat_completion("Configured vision endpoint")}
        end,
        parent
      )

    {_server, override_endpoint} =
      OpenAIStub.start!(
        fn conn, _body ->
          send(parent, {:override_authorization, Plug.Conn.get_req_header(conn, "authorization")})
          {200, OpenAIStub.chat_completion("Overridden vision endpoint")}
        end,
        parent
      )

    SystemConfigFixtures.seed_image_to_text_config(%{
      api_key: "synthetic-stored-key",
      endpoint: configured_endpoint
    })

    path = Path.join(root, "document.docx")
    File.cp!(@fixture, path)

    assert {:ok, configured_markdown} =
             DocumentConversion.read_file(path,
               describe_images: true,
               endpoint: configured_endpoint
             )

    assert configured_markdown =~ "Configured vision endpoint"

    assert {:ok, overridden_markdown} =
             DocumentConversion.read_file(path,
               describe_images: true,
               endpoint: override_endpoint,
               api_key: "synthetic-override-key"
             )

    assert overridden_markdown =~ "Overridden vision endpoint"

    for _asset <- 1..3 do
      assert_received {:configured_authorization, ["Bearer synthetic-stored-key"]}
      assert_received {:override_authorization, ["Bearer synthetic-override-key"]}
    end

    refute_received {:configured_authorization, _}
    refute_received {:override_authorization, _}
  end

  @tag :tmp_dir
  property "blank credentials cannot authorize Office wrappers to use an explicit endpoint", %{
    tmp_dir: root
  } do
    blank_key = list_of(member_of([" ", "\t", "\n", "\u00A0"]), max_length: 12)

    check all(whitespace <- blank_key) do
      opts = [
        describe_images: true,
        endpoint: "http://127.0.0.1:1/v1",
        api_key: Enum.join(whitespace)
      ]

      for {converter, extension} <- [{DocxToMd, "docx"}, {PptxToMd, "pptx"}, {XlsxToMd, "xlsx"}] do
        assert {:error, :image_description_unavailable} =
                 converter.run(Path.join(root, "missing.#{extension}"), nil, opts)

        assert {:error, :image_description_unavailable} =
                 converter.run_folder(Path.join(root, "missing"), Path.join(root, "output"), opts)
      end
    end
  end
end
