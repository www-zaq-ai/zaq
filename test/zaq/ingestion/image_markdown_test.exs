defmodule Zaq.Ingestion.ImageMarkdownStepStub do
  def get(:zaq, :image_to_text_step_module, _default), do: __MODULE__

  def run_single(image_path, output_json, vision_opts) do
    send(self(), {:image_step_called, image_path, output_json, vision_opts})

    with {:ok, _image_bytes} <- File.read(image_path),
         :ok <-
           File.write(
             output_json,
             Jason.encode!(%{Path.basename(image_path) => "Fixture description"})
           ) do
      {:ok, "ok"}
    end
  end
end

defmodule Zaq.Ingestion.ImageMarkdownTest do
  use Zaq.DataCase, async: false

  alias Zaq.Ingestion.ImageMarkdown
  alias Zaq.Ingestion.ImageMarkdownStepStub
  alias Zaq.SystemConfigFixtures

  @image_to_text_config %{
    api_key: "test-api-key",
    model: "test-model",
    endpoint: "http://localhost:11434/v1"
  }

  setup do
    SystemConfigFixtures.seed_image_to_text_config(@image_to_text_config)
    :ok
  end

  @tag :tmp_dir
  test "falls back to the original input when a safe alias cannot be created", %{
    tmp_dir: tmp_dir
  } do
    image_path = Path.join([tmp_dir, "missing", "résumé.png"])
    markdown_path = Path.join(tmp_dir, "result.md")
    refute File.exists?(Path.dirname(image_path))

    assert {:error, :enoent} =
             ImageMarkdown.convert(image_path, markdown_path, config: ImageMarkdownStepStub)

    assert_received {:image_step_called, ^image_path, output_json, _vision_opts}
    refute File.exists?(markdown_path)
    refute File.exists?(output_json)
  end

  @tag :tmp_dir
  test "omits a persisted blank model from the image step options", %{tmp_dir: tmp_dir} do
    assert {:ok, _config} =
             Zaq.System.set_config("image_to_text.model", "", empty_values: [])

    image_path = Path.join(tmp_dir, "diagram.png")
    markdown_path = Path.join(tmp_dir, "diagram.md")
    File.write!(image_path, "fixture bytes")

    expected = "> **[Image: diagram.png]**\n> Fixture description\n"

    assert {:ok, ^expected} =
             ImageMarkdown.convert(image_path, markdown_path, config: ImageMarkdownStepStub)

    assert File.read!(markdown_path) == expected

    assert_received {:image_step_called, ^image_path, output_json, vision_opts}
    assert vision_opts[:api_key] == "test-api-key"
    assert vision_opts[:endpoint] == "http://localhost:11434/v1"
    refute Keyword.has_key?(vision_opts, :model)
    refute File.exists?(output_json)
  end
end
