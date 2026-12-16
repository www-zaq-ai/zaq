defmodule Zaq.Ingestion.OfficeCredentialTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.DocumentConversion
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
end
