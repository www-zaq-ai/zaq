defmodule Zaq.Ingestion.OfflineConversionContractTest do
  use Zaq.DataCase, async: true

  alias Zaq.Embedding.Client
  alias Zaq.Ingestion.{Document, DocumentConversion}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  @fixture_dir Path.expand("../../fixtures/offline_conversion", __DIR__)

  setup do
    SystemConfigFixtures.seed_embedding_config()
    Req.Test.stub(Client, &Req.Test.json(&1, OpenAIStub.embedding_response(1536)))
    :ok
  end

  defmodule FailingPptxConverter do
    def get(:zaq, :pptx_to_md_module, _default), do: __MODULE__
    def run(_input, _output), do: {:error, %{exit_code: 1, output: "script failed"}}
  end

  @tag :tmp_dir
  test "returns the Office converter error when no Markdown was written", %{tmp_dir: tmp_dir} do
    input = Path.join(tmp_dir, "broken.pptx")
    File.write!(input, "invalid Office archive")

    assert {:error, %{exit_code: 1, output: "script failed"}} =
             DocumentConversion.read_file(input, config: FailingPptxConverter)

    refute File.exists?(Path.rootname(input) <> ".md")
  end

  for {extension, fixture_name, expected_text} <- [
        {"pdf", "pdf_text_page.pdf", "ZAQ 568 PDF contract: amber lantern guides the archive."},
        {"pptx", "pptx_text_slide.pptx",
         "ZAQ 568 PPTX contract: cobalt compass marks the route."},
        {"xlsx", "xlsx_data_table.xlsx", "silver orchard records the total"},
        {"md", "markdown_prose.md", "The cedar notebook preserves local prose."},
        {"csv", "csv_data_table.csv", "The violet harbor lists arrivals"}
      ] do
    @tag :tmp_dir
    test "indexes genuine #{String.upcase(extension)} content", %{tmp_dir: tmp_dir} do
      extension = unquote(extension)
      expected_text = unquote(expected_text)
      fixture = Path.join(@fixture_dir, unquote(fixture_name))
      name = "contract.#{extension}"
      input = File.read!(fixture)
      job = IndexingFixtures.queue_download!(name, input, MIME.from_path(name))

      assert {:ok, %Document{} = document, %{status: "completed"}} =
               IndexingFixtures.complete!(job)

      assert document.content =~ expected_text
      assert String.valid?(document.content)

      if extension in ~w(pdf pptx xlsx) do
        refute String.starts_with?(document.content, "PK")
        refute String.starts_with?(document.content, "%PDF")
        refute document.content =~ <<0>>
        refute document.content =~ "[Content_Types].xml"
        refute document.content =~ ~r/<(?:\?xml|p:sld|worksheet)\b/

        scratch_input = Path.join(tmp_dir, name)
        File.write!(scratch_input, input)
        File.write!(Path.rootname(scratch_input) <> ".md", "Stale converter output")
        assert {:ok, converted} = DocumentConversion.read_file(scratch_input, [])
        assert converted =~ expected_text
        refute converted =~ "Stale converter output"
      end

      if extension == "csv" do
        assert document.content =~ ~r/\|\s*Record\s*\|\s*Meaning\s*\|/
      end
    end
  end
end
