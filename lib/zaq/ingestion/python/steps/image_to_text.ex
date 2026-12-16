defmodule Zaq.Ingestion.Python.Steps.ImageToText do
  @moduledoc """
  Runs Python image descriptions and shares vision arguments with document converters.

  PDF and Office conversions share the Image-to-Text settings and prompt.
  `ping/0` tests the stored configuration.
  """

  alias Zaq.Agent.PromptTemplate
  alias Zaq.Ingestion.Python.Runner

  @doc """
  Resolves vision options for PDF conversion. Without a key, optional
  descriptions are skipped and required descriptions fail before conversion.
  """
  @spec document_options(keyword()) :: {:ok, keyword()} | {:error, :image_description_unavailable}
  def document_options(opts) do
    config = Zaq.System.get_image_to_text_config()
    api_key = opts[:api_key] || config.api_key
    resolve_document_options(opts, config, api_key)
  end

  @doc "Resolves Office vision options, limiting the stored key to its configured endpoint."
  @spec office_document_options(keyword()) ::
          {:ok, keyword()} | {:error, :image_description_unavailable}
  def office_document_options(opts) do
    config = Zaq.System.get_image_to_text_config()
    endpoint = if opts[:endpoint] in [nil, false, ""], do: config.endpoint, else: opts[:endpoint]
    stored_api_key = if endpoint == config.endpoint, do: config.api_key

    api_key = opts[:api_key] || stored_api_key
    api_key = if usable_api_key?(api_key), do: api_key

    resolve_document_options(Keyword.put(opts, :endpoint, endpoint), config, api_key)
  end

  defp resolve_document_options(opts, config, api_key) do
    cond do
      api_key not in [nil, ""] ->
        options = [
          api_key: api_key,
          endpoint: opts[:endpoint] || config.endpoint,
          model: opts[:model] || config.model,
          prompt: image_prompt(),
          on_progress: opts[:on_progress]
        ]

        {:ok, Enum.reject(options, fn {_key, value} -> value in [nil, ""] end)}

      opts[:require_image_descriptions] == true ->
        {:error, :image_description_unavailable}

      true ->
        {:ok, []}
    end
  end

  defp image_prompt do
    case PromptTemplate.get_active("image_to_text") do
      {:ok, prompt} -> prompt
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Tests the image-to-text pipeline by invoking the Python script with `--ping`.

  Returns `:ok` on success, `{:error, reason}` otherwise.
  """
  @spec ping() :: :ok | {:error, String.t()}
  def ping do
    cfg = Zaq.System.get_image_to_text_config()
    opts = [api_key: cfg.api_key, endpoint: cfg.endpoint, model: cfg.model]

    case run_converter("image_to_text.py", ["--ping"], opts) do
      {:ok, _} -> :ok
      {:error, %{output: output}} -> {:error, output}
    end
  end

  def run(images_folder, output_json, opts) when is_list(opts) do
    run_converter(
      "image_to_text.py",
      ["--folder", images_folder, "--output", output_json],
      opts
    )
  end

  def run(images_folder, output_json, api_key) when is_binary(api_key) do
    run(images_folder, output_json, api_key: api_key)
  end

  def run_single(image_path, output_json, opts) when is_list(opts) do
    run_converter("image_to_text.py", [image_path, "--output", output_json], opts)
  end

  def run_single(image_path, output_json, api_key) when is_binary(api_key) do
    run_single(image_path, output_json, api_key: api_key)
  end

  @doc "Runs a converter with vision options and rejects system prompts read from stdin."
  def run_converter(script, args, opts) do
    cond do
      "-" in Keyword.get_values(opts, :system_prompt_file) ->
        {:error, :unsupported_prompt_stdin}

      opts[:describe_images] == true and opts[:endpoint] not in [nil, false, ""] and
          not usable_api_key?(opts[:api_key]) ->
        {:error, :image_description_unavailable}

      true ->
        Runner.run(script, args ++ build_args(opts),
          on_progress: opts[:on_progress],
          redact: api_key_for_redaction(opts[:api_key])
        )
    end
  end

  defp api_key_for_redaction(key) when key in [nil, false, ""] do
    System.get_env("SCALEWAY_API_KEY")
  end

  defp api_key_for_redaction(key), do: key

  defp usable_api_key?(key), do: is_binary(key) and String.trim(key) != ""

  defp build_args(opts) do
    args = []
    args = if opts[:api_key], do: args ++ ["--api-key", opts[:api_key]], else: args
    args = if opts[:endpoint], do: args ++ ["--api-url", opts[:endpoint]], else: args
    args = if opts[:model], do: args ++ ["--model", opts[:model]], else: args
    args = if opts[:prompt], do: args ++ ["--prompt", opts[:prompt]], else: args

    args =
      args ++
        (opts
         |> Keyword.take([
           :system_prompt,
           :system_prompt_file,
           :prompt_mode,
           :request_timeout,
           :images_dir,
           :report,
           :report_folder
         ])
         |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
         |> OptionParser.to_argv())

    args = if opts[:describe_images] == true, do: args ++ ["--describe-images"], else: args
    args = if opts[:clean] == false, do: args ++ ["--no-clean"], else: args
    args = if opts[:quiet] == true, do: args ++ ["--quiet"], else: args
    args
  end
end
