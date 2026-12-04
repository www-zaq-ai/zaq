defmodule Zaq.Ingestion.Python.Steps.ImageToText do
  @moduledoc """
  Runs Python image descriptions and shares vision arguments with document converters.

  Conversion callers supply resolved credentials and prompts. `ping/0` tests the
  Image-to-Text configuration stored in System settings.
  """

  alias Zaq.Ingestion.Python.Runner

  @doc """
  Tests the image-to-text pipeline by invoking the Python script with `--ping`.

  Returns `:ok` on success, `{:error, reason}` otherwise.
  """
  @spec ping() :: :ok | {:error, String.t()}
  def ping do
    cfg = Zaq.System.get_image_to_text_config()
    args = [api_key: cfg.api_key, endpoint: cfg.endpoint, model: cfg.model]

    case Runner.run("image_to_text.py", ["--ping"] ++ build_args(args)) do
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
    Runner.run(
      "image_to_text.py",
      [image_path, "--output", output_json] ++ build_args(opts)
    )
  end

  def run_single(image_path, output_json, api_key) when is_binary(api_key) do
    run_single(image_path, output_json, api_key: api_key)
  end

  @doc "Runs an image-description converter with vision options and progress callbacks."
  def run_converter(script, args, opts) do
    Runner.run(script, args ++ build_args(opts), Keyword.take(opts, [:on_progress]))
  end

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
