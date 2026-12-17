defmodule Zaq.Ingestion.Python.Steps.DocxToMd do
  @moduledoc false

  alias Zaq.Ingestion.Python.Steps.ImageToText

  @doc """
  Convert a DOCX file to Markdown using the Python `docx_to_md.py` script.
  The output path defaults to the same basename with a `.md` extension.

  See `Zaq.Ingestion.Python.Steps.ImageToText.run_converter/3` for Office image options.
  """
  def run(docx_path, md_path \\ nil, opts \\ []) do
    md_path = md_path || Path.rootname(docx_path) <> ".md"
    ImageToText.run_converter("docx_to_md.py", [docx_path, "--output", md_path], opts)
  end

  @doc """
  Convert all DOCX files in `input_folder` to Markdown,
  writing results into `output_folder` (preserving sub-folder structure).

  See `Zaq.Ingestion.Python.Steps.ImageToText.run_converter/3` for Office image options.
  """
  def run_folder(input_folder, output_folder, opts \\ []) do
    ImageToText.run_converter(
      "docx_to_md.py",
      ["--input-folder", input_folder, "--output-folder", output_folder],
      opts
    )
  end
end
