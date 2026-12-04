defmodule Zaq.Ingestion.Python.Steps.DocxToMd do
  @moduledoc false

  alias Zaq.Ingestion.Python.Steps.ImageToText

  @doc """
  Convert a DOCX file to Markdown using the Python `docx_to_md.py` script.
  The output path defaults to the same basename with a `.md` extension.

  Set `:describe_images` to include image descriptions. Vision options are
  `:api_key`, `:endpoint`, `:model`, `:prompt`, `:system_prompt`,
  `:system_prompt_file`, `:prompt_mode`, `:request_timeout` (seconds), and `:clean`.
  `:report` overrides `<output>.result.json`; `:on_progress` receives progress maps.
  Description failures preserve existing Markdown. Temporary images are removed.
  `:images_dir` retains extracted images and cannot accompany description mode.
  """
  def run(docx_path, md_path \\ nil, opts \\ []) do
    md_path = md_path || Path.rootname(docx_path) <> ".md"
    ImageToText.run_converter("docx_to_md.py", [docx_path, "--output", md_path], opts)
  end

  @doc """
  Convert all DOCX files in `input_folder` to Markdown,
  writing results into `output_folder` (preserving sub-folder structure).
  Accepts the image options from `run/3`; `:report_folder` selects per-file reports.
  """
  def run_folder(input_folder, output_folder, opts \\ []) do
    ImageToText.run_converter(
      "docx_to_md.py",
      ["--input-folder", input_folder, "--output-folder", output_folder],
      opts
    )
  end
end
