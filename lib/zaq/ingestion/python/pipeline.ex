defmodule Zaq.Ingestion.Python.Pipeline do
  @moduledoc """
  Elixir orchestrator for the PDF → clean markdown pipeline.

  The pipeline uses the configured vision provider to describe images.
  Without an API key, it skips image descriptions and produces text-only
  Markdown by default. With `require_image_descriptions: true`, it returns
  `{:error, :image_description_unavailable}` before conversion if the key is missing.

  ## Usage

      Pipeline.run("/path/to/report.pdf")
      # => {:ok, "/path/to/report.md"} | {:error, reason}

  """

  require Logger

  alias Zaq.Ingestion.Python.Steps.{
    CleanMd,
    ImageDedup,
    ImageToText,
    InjectDescriptions,
    PdfToMd
  }

  @doc """
  Run the full pipeline for a single PDF.
  Returns `{:ok, md_path}` on success.

  Set `:require_image_descriptions` to fail before conversion if vision credentials
  are unavailable. Without this option, the pipeline can return text-only Markdown.
  """
  @spec run(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(pdf_path, opts \\ []) do
    with {:ok, vision_opts} <- ImageToText.document_options(opts) do
      convert(pdf_path, opts, vision_opts)
    end
  end

  defp convert(original_pdf_path, opts, vision_opts) do
    md_path = opts[:output] || Path.rootname(original_pdf_path) <> ".md"
    base = opts[:base] || resolve_volume_base(original_pdf_path)

    images_dir =
      opts[:images_dir] ||
        Path.join(System.tmp_dir!(), "zaq_images_#{System.unique_integer([:positive])}")

    {pipeline_pdf_path, cleanup_pdf_alias} = prepare_pdf_input(original_pdf_path)

    pdf_name = Path.basename(pipeline_pdf_path, ".pdf")
    images_folder = Path.join(images_dir, pdf_name)
    descriptions_json = Path.join(images_folder, "descriptions.json")

    result =
      try do
        with {:ok, _} <- PdfToMd.run(pipeline_pdf_path, md_path, images_dir),
             {:ok, _} <- ImageDedup.run(images_folder),
             {:ok, _} <- CleanMd.run(md_path, images_folder),
             {:ok, _} <-
               maybe_image_to_text(vision_opts, images_folder, descriptions_json),
             {:ok, _} <- maybe_inject_descriptions(vision_opts, md_path, descriptions_json) do
          {:ok, md_path}
        end
      after
        cleanup_pdf_alias.()
      end

    case result do
      {:ok, md_path} ->
        strip_local_image_refs(md_path)
        File.rm_rf!(images_dir)
        {:ok, md_path}

      {:error, reason} ->
        move_to_debug(base, images_folder, pdf_name)
        File.rm_rf!(images_dir)
        {:error, reason}
    end
  end

  # --- Private ---

  defp resolve_volume_base(pdf_path) do
    Path.dirname(pdf_path)
  end

  defp maybe_image_to_text([], _folder, _output) do
    Logger.warning("[Pipeline] No API key — skipping image descriptions")
    {:ok, :skipped}
  end

  defp maybe_image_to_text(opts, images_folder, descriptions_json) do
    ImageToText.run(images_folder, descriptions_json, opts)
  end

  defp maybe_inject_descriptions([], _md_path, _descriptions_json) do
    {:ok, :skipped}
  end

  defp maybe_inject_descriptions(opts, md_path, descriptions_json) do
    if File.exists?(descriptions_json) do
      InjectDescriptions.run(md_path, descriptions_json, redact: opts[:api_key])
    else
      Logger.info("[Pipeline] No descriptions.json found — skipping injection")
      {:ok, :skipped}
    end
  end

  # Removes markdown image references pointing to local absolute paths (e.g. /tmp/...).
  # These are left behind when the image-to-text step is skipped (no API key).
  # Keeping them causes 404s in the preview because Phoenix does not serve /tmp.
  @doc false
  def strip_local_image_refs(md_path) do
    case File.read(md_path) do
      {:ok, content} ->
        stripped = Regex.replace(~r/!\[[^\]]*\]\(\/[^)]+\)\n?/, content, "")

        if stripped != content do
          File.write!(md_path, stripped)
          Logger.info("[Pipeline] Stripped local image references from #{md_path}")
        end

        :ok

      {:error, reason} ->
        Logger.warning(
          "[Pipeline] Could not strip image refs from #{md_path}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp move_to_debug(base, images_folder, pdf_name) do
    if File.dir?(images_folder) do
      debug_dir = Path.join(base, "debugging")
      debug_dest = Path.join(debug_dir, pdf_name)
      File.mkdir_p!(debug_dir)
      File.rename(images_folder, debug_dest)
      Logger.warning("[Pipeline] Debug images saved to: #{debug_dest}")
    end
  end

  defp prepare_pdf_input(pdf_path) do
    basename = Path.basename(pdf_path)

    if String.contains?(basename, " ") do
      alias_path = build_pdf_alias_path(pdf_path)

      case create_pdf_alias(pdf_path, alias_path) do
        :ok ->
          Logger.info("[Pipeline] Using temporary PDF alias for processing: #{alias_path}")
          {alias_path, fn -> cleanup_pdf_alias(alias_path) end}

        {:error, reason} ->
          Logger.warning(
            "[Pipeline] Failed to create PDF alias, using original path: #{inspect(reason)}"
          )

          {pdf_path, fn -> :ok end}
      end
    else
      {pdf_path, fn -> :ok end}
    end
  end

  defp build_pdf_alias_path(pdf_path) do
    dir = Path.dirname(pdf_path)
    ext = Path.extname(pdf_path)

    normalized_stem =
      pdf_path
      |> Path.basename(ext)
      |> String.replace(~r/\s+/, "_")

    candidate = Path.join(dir, normalized_stem <> ext)

    if File.exists?(candidate) do
      unique = System.unique_integer([:positive])
      Path.join(dir, "#{normalized_stem}__zaq_tmp_#{unique}#{ext}")
    else
      candidate
    end
  end

  defp create_pdf_alias(source, alias_path) do
    case File.ln_s(source, alias_path) do
      :ok ->
        :ok

      {:error, _} ->
        File.cp(source, alias_path)
    end
  end

  defp cleanup_pdf_alias(alias_path) do
    case File.rm(alias_path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("[Pipeline] Failed to remove temporary PDF alias: #{inspect(reason)}")
        :ok
    end
  end
end
