defmodule Zaq.Ingestion.DocumentConversion do
  @moduledoc """
  Owns file-to-Markdown conversion for ingestion and standalone callers.

  A Record supplies the downloaded representation, not permission to use its
  source identity elsewhere. Standalone conversion never redeems handles or
  opens user-supplied paths. Ingestion can also convert its trusted local files.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Ingestion.{FTSBackend, ImageMarkdown, OfficeMarkdown, RecordSource}
  alias Zaq.Ingestion.Python.Pipeline
  alias Zaq.Ingestion.Python.Steps.{DocxToMd, ImageToText, PptxToMd, XlsxToMd}
  alias Zaq.Ingestion.TemporaryMaterializationStore

  NimbleCSV.define(Zaq.Ingestion.CSVParser, separator: ",", escape: "\"")
  alias Zaq.Ingestion.CSVParser

  @office_extensions ~w(.docx .pptx .xlsx)
  @text_extensions ~w(.csv .md .markdown)
  @ingestion_extensions ~w(.txt .png .jpg .jpeg)
  @input_extensions [".pdf" | @text_extensions ++ @office_extensions]
  @converter_extensions @input_extensions ++ @ingestion_extensions
  @extensions_without_image_mode @text_extensions ++ @ingestion_extensions
  @max_input_bytes RecordSource.max_input_bytes()
  @max_markdown_bytes 5 * 1024 * 1024
  @max_ingestion_markdown_bytes 100 * 1024 * 1024

  @doc "Returns the Markdown limit for a standalone request or trusted ingestion."
  def markdown_limit(%{ingestion_input: true}), do: @max_ingestion_markdown_bytes
  def markdown_limit(_context), do: @max_markdown_bytes

  @doc """
  Converts a materialized Record with the limits and progress reporting of its caller.

  PDF defaults to `describe`. When `image_handling` is omitted for Office,
  ingestion uses configured vision and standalone conversion ignores images.
  """
  def convert(%{record: record} = request, context) do
    with {:ok, input} <- prepare(record, request[:image_handling], context),
         do: convert_prepared(input, context)
  end

  def convert(_request, _context), do: {:error, :materialized_file_required}

  @doc """
  Prepares private converter input on the Ingestion role.

  Decoding inherits the parent Action's local audit context. Decoded bytes are
  private event input, never a workflow result.
  """
  @spec prepare(Record.t(), String.t() | nil, map()) :: {:ok, map()} | {:error, atom()}
  def prepare(%Record{content: rows} = record, image_handling, context) when is_list(rows) do
    if rows == [] do
      {:error, :materialized_file_required}
    else
      prepare(normalize_rows(record), image_handling, context)
    end
  end

  def prepare(%Record{id: id, kind: :file, content: content} = record, image_handling, context)
      when is_binary(id) and is_binary(content) and content != "" do
    extension = RecordSource.download_extension(record, record)

    with :ok <- supported_extension(extension, context),
         {:ok, mode} <- image_mode(extension, image_handling, context),
         {:ok, bytes} <-
           RecordSource.download_bytes(record, @max_input_bytes, context) do
      {:ok,
       %{bytes: bytes, extension: extension, image_mode: mode, source: source_metadata(record)}}
    end
  end

  def prepare(_record, _image_handling, _context), do: {:error, :materialized_file_required}

  @doc "Normalizes a tabular export to Markdown before applying the ordinary byte limits."
  def normalize_rows(%Record{kind: :file, content: rows} = record) when is_list(rows) do
    content = RecordSource.rows_to_markdown(rows)
    attributes = Map.put(record.attributes || %{}, "encoding", "utf-8")
    %{record | content: content, mime_type: "text/markdown", attributes: attributes}
  end

  def normalize_rows(record), do: record

  defp supported_extension(extension, _context) when extension in @input_extensions, do: :ok

  defp supported_extension(extension, %{ingestion_input: true})
       when extension in @ingestion_extensions,
       do: :ok

  defp supported_extension(_extension, _context), do: {:error, :unsupported_document_format}

  defp image_mode(".pdf", mode, _context) when mode in [nil, "describe"], do: {:ok, :describe}

  defp image_mode(extension, nil, %{ingestion_input: true}) when extension in @office_extensions,
    do: {:ok, :auto}

  defp image_mode(extension, mode, _context)
       when extension in @office_extensions and mode in [nil, "ignore"],
       do: {:ok, :ignore}

  defp image_mode(extension, "describe", _context) when extension in @office_extensions,
    do: {:ok, :describe}

  defp image_mode(extension, nil, _context) when extension in @extensions_without_image_mode,
    do: {:ok, :none}

  defp image_mode(_extension, _mode, _context), do: {:error, :unsupported_image_handling}

  @doc "Converts private input from `prepare/3` on the Ingestion node."
  @spec convert_prepared(map(), map()) :: {:ok, map()} | {:error, atom()}
  def convert_prepared(
        %{
          bytes: bytes,
          extension: extension,
          image_mode: mode,
          source: %{record_id: id} = source
        },
        context
      )
      when is_binary(id) and is_binary(bytes) and byte_size(bytes) <= @max_input_bytes and
             extension in @converter_extensions do
    record = %Record{id: id, kind: :file}

    result =
      TemporaryMaterializationStore.with_original(record, bytes, extension, fn stored ->
        opts = conversion_options(stored.root_path, mode)

        opts =
          opts
          |> Keyword.replace(
            :require_image_descriptions,
            Map.get(context, :require_image_descriptions, true)
          )
          |> Keyword.put(:on_progress, context[:on_progress])

        read_file(stored.absolute_path, opts)
      end)

    with {:ok, markdown} <- result,
         {:ok, markdown} <- finalize(markdown, mode, markdown_limit(context)) do
      {:ok,
       %{
         content: markdown,
         name: markdown_name(source[:name]),
         mime_type: "text/markdown",
         source: source
       }}
    else
      {:error, reason} = error
      when reason in [:image_description_unavailable, :markdown_too_large] ->
        error

      {:error, _reason} ->
        {:error, :document_conversion_failed}
    end
  end

  def convert_prepared(_input, _context), do: {:error, :document_conversion_failed}

  @doc """
  Converts a trusted local file without indexing it. The caller owns its scratch
  files. Ingestion reports conversion progress. Office images are described when
  vision is configured. `describe_images: true` requires usable vision
  credentials before conversion, and `describe_images: false` skips vision.
  Office vision options can override the stored API key, endpoint, model and prompt.
  """
  @spec read_file(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def read_file(path, opts) do
    output = Path.rootname(path) <> ".md"

    case path |> Path.extname() |> String.downcase() do
      ".pdf" ->
        pipeline = Zaq.Config.get(:zaq, :pdf_pipeline_module, Pipeline, opts)

        pipeline_opts =
          Keyword.take(opts, [:on_progress, :images_dir, :require_image_descriptions])

        read_converted(pipeline.run(path, pipeline_opts), output)

      ".docx" ->
        convert_office(path, output, opts, :docx_to_md_module, DocxToMd)

      ".pptx" ->
        convert_office(path, output, opts, :pptx_to_md_module, PptxToMd)

      ".xlsx" ->
        convert_office(path, output, opts, :xlsx_to_md_module, XlsxToMd)

      extension when extension in [".png", ".jpg", ".jpeg"] ->
        ImageMarkdown.convert(path, output, opts)

      ".csv" ->
        with {:ok, text} <- read_text(path) do
          rows = CSVParser.parse_string(text, skip_headers: false)
          {:ok, rows_to_markdown_table(rows)}
        end

      _extension ->
        read_text(path)
    end
  end

  defp convert_office(path, output, opts, config_key, default) do
    converter = Zaq.Config.get(:zaq, config_key, default, opts)

    with {:ok, options} <- office_options(opts),
         {:ok, _} <- run_office_converter(converter, path, output, options),
         {:ok, markdown} <- read_text(output) do
      if options == [] and opts[:ignore_images_on_fallback] do
        finalize(markdown, :ignore, @max_ingestion_markdown_bytes)
      else
        {:ok, markdown}
      end
    end
  end

  defp run_office_converter(converter, path, output, []), do: converter.run(path, output)

  defp run_office_converter(converter, path, output, opts) do
    if opts[:report] in [nil, ""] do
      with_office_report(fn report ->
        converter.run(path, output, Keyword.put(opts, :report, report))
      end)
    else
      converter.run(path, output, opts)
    end
  end

  defp with_office_report(convert) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    directory = Path.join(System.tmp_dir!(), "zaq-office-report-#{suffix}")

    with :ok <- File.mkdir(directory) do
      try do
        with :ok <- File.chmod(directory, 0o700) do
          report = Path.join(directory, "report.json")
          convert.(report) |> omit_temporary_report_reference(report)
        end
      after
        File.rm_rf(directory)
      end
    end
  end

  defp omit_temporary_report_reference({:error, %{output: output} = error}, report)
       when is_binary(output) do
    output = String.replace(output, "; see #{report}: ", ": ", global: false)
    {:error, %{error | output: output}}
  end

  defp omit_temporary_report_reference(conversion, _report), do: conversion

  defp office_options(opts) do
    if opts[:describe_images] == false do
      {:ok, []}
    else
      office_description_options(opts)
    end
  end

  defp office_description_options(opts) do
    required = opts[:describe_images] == true or opts[:require_image_descriptions] == true

    with {:ok, [_ | _] = vision_opts} <-
           ImageToText.office_document_options(
             Keyword.put(opts, :require_image_descriptions, required)
           ) do
      overrides =
        Keyword.take(opts, [
          :system_prompt,
          :system_prompt_file,
          :prompt_mode,
          :request_timeout,
          :clean,
          :report
        ])

      {:ok, [describe_images: true] ++ Keyword.merge(vision_opts, overrides)}
    end
  end

  defp read_converted({:ok, _}, output), do: read_text(output)
  defp read_converted(error, _output), do: error

  defp read_text(path) do
    with {:ok, content} <- File.read(path), do: {:ok, FTSBackend.sanitize_utf8_text(content)}
  end

  defp rows_to_markdown_table([]), do: ""

  defp rows_to_markdown_table([header | rest]) do
    header_row = "| " <> Enum.map_join(header, " | ", &to_string/1) <> " |"
    separator = "|" <> Enum.map_join(header, "|", fn _ -> " --- " end) <> "|"

    data_rows =
      Enum.map(rest, fn row -> "| " <> Enum.map_join(row, " | ", &to_string/1) <> " |" end)

    Enum.join([header_row, separator | data_rows], "\n")
  end

  defp conversion_options(root, :describe) do
    [
      describe_images: true,
      images_dir: Path.join(root, "images"),
      require_image_descriptions: true
    ]
  end

  defp conversion_options(_root, :ignore), do: [describe_images: false]
  defp conversion_options(_root, :auto), do: [ignore_images_on_fallback: true]
  defp conversion_options(_root, :none), do: []

  defp finalize(markdown, _mode, limit) when byte_size(markdown) > limit,
    do: {:error, :markdown_too_large}

  defp finalize(markdown, :ignore, _limit), do: {:ok, OfficeMarkdown.ignore_images(markdown)}
  defp finalize(markdown, _mode, _limit), do: {:ok, markdown}

  defp markdown_name(name) when is_binary(name) do
    stem = name |> String.replace("\\", "/") |> Path.basename() |> Path.rootname()
    if stem in ["", ".", "..", "/"], do: "document.md", else: stem <> ".md"
  end

  defp markdown_name(_name), do: "document.md"

  defp source_metadata(%Record{id: id, name: name, mime_type: mime_type}) do
    %{record_id: id}
    |> maybe_put(:name, name)
    |> maybe_put(:mime_type, mime_type)
  end

  defp maybe_put(fields, key, value) when is_binary(value), do: Map.put(fields, key, value)
  defp maybe_put(fields, _key, _value), do: fields
end
