defmodule Zaq.Ingestion.Python.Steps.PptxToMd do
  @moduledoc false

  alias Zaq.Ingestion.Python.Steps.ImageToText

  @doc """
  Convert a PPTX file to Markdown using the Python `pptx_to_md.py` script.
  The output path defaults to the same basename with a `.md` extension.

  See `Zaq.Ingestion.Python.Steps.ImageToText.run_converter/3` for Office image options.
  """
  def run(pptx_path, md_path \\ nil, opts \\ []) do
    md_path = md_path || Path.rootname(pptx_path) <> ".md"
    ImageToText.run_converter("pptx_to_md.py", [pptx_path, "--output", md_path], opts)
  end

  @doc """
  Convert all PPTX files in `input_folder` to Markdown,
  writing results into `output_folder` (preserving sub-folder structure).

  See `Zaq.Ingestion.Python.Steps.ImageToText.run_converter/3` for Office image options.
  """
  def run_folder(input_folder, output_folder, opts \\ []) do
    ImageToText.run_converter(
      "pptx_to_md.py",
      ["--input-folder", input_folder, "--output-folder", output_folder],
      opts
    )
  end
end
