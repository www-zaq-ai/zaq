defmodule Zaq.Agent.Actions.TranscribeImage do
  @moduledoc """
  Generates text from an authorized image Record and a caller-supplied prompt.

  Uses the configured image-to-text model through ReqLLM multimodal generation.
  Lazy Records and signed handles use the source's normal access rules. Trusted
  materialized Records can supply image bytes directly.
  """

  alias Jido.Action.Error, as: ActionError
  alias Jido.Action.Tool
  alias ReqLLM.{Context, Response}
  alias ReqLLM.Message.ContentPart
  alias Zaq.Agent.Actions.TranscriptionInput
  alias Zaq.Agent.{ErrorMessage, ProviderSpec}
  alias Zaq.System

  @max_image_bytes 25 * 1024 * 1024
  @inference_timeout_ms 30_000

  use Zaq.Engine.Workflows.Action,
    name: "transcribe_image",
    description: """
    Use the configured image-to-text model to describe an image or extract its text.
    Pass a lazy image Record or `record: {materialization_handle: ...}` with a signed
    handle or its opaque alias. Workflows can also pass a trusted materialized file
    Record. Supply a prompt describing what to return. Accepts PNG, JPEG, GIF, and
    WebP up to 25 MiB, or a smaller limit set by the source or model provider.
    """,
    schema:
      Zoi.object(%{
        record: TranscriptionInput.record_schema(),
        prompt:
          Zoi.string(description: "Instructions for the vision model")
          |> Zoi.refine({__MODULE__, :validate_prompt, []})
      }),
    output_schema: Zoi.object(%{text: Zoi.string()})

  @doc "Allows time for image materialization followed by bounded inference."
  @spec tool_timeout_ms() :: pos_integer()
  def tool_timeout_ms, do: 60_000

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @doc false
  def validate_prompt(prompt, _opts) do
    if String.valid?(prompt) and String.trim(prompt) != "",
      do: :ok,
      else: {:error, "must be a non-blank prompt"}
  end

  @impl Jido.Action
  def run(params, context) do
    with {:ok, %{record: record, prompt: prompt}} <- validate_params(params) do
      transcribe(record, prompt, context)
    end
  end

  defp transcribe(record, prompt, context) do
    max_bytes = max_image_bytes(context)

    with {:runtime, {:ok, model, opts}} <-
           {:runtime, ProviderSpec.operation_runtime(System.get_image_to_text_config())},
         {:materialization, {:ok, materialized}} <-
           {:materialization, TranscriptionInput.materialize(record, context, max_bytes)},
         {:image, {:ok, image}} <- {:image, image_part(materialized, max_bytes)},
         {:request, {:ok, response}} <- {:request, generate(model, prompt, image, opts)},
         {:response, {:ok, text}} <- {:response, response_text(response)} do
      {:ok, %{text: text}}
    else
      {stage, {:error, reason}} -> failure(stage, reason)
    end
  rescue
    _ -> error("image_transcription_request_failed")
  end

  defp max_image_bytes(context) do
    configured_limit =
      Zaq.Config.get(:zaq, :message_trace_artifact_max_bytes, @max_image_bytes,
        config: context[:config]
      )

    if is_integer(configured_limit) and configured_limit > 0,
      do: min(configured_limit, @max_image_bytes),
      else: @max_image_bytes
  end

  defp image_part(record, max_bytes) do
    with {:ok, bytes} <- TranscriptionInput.decode(record, max_bytes),
         true <- image_signature?(record.mime_type, bytes) do
      {:ok, ContentPart.image(bytes, record.mime_type)}
    else
      _ -> {:error, :invalid_image}
    end
  end

  defp image_signature?("image/png", <<137, "PNG", 13, 10, 26, 10, _rest::binary>>), do: true
  defp image_signature?("image/jpeg", <<255, 216, 255, _rest::binary>>), do: true

  defp image_signature?("image/gif", <<"GIF", version::binary-size(3), _rest::binary>>)
       when version in ["87a", "89a"],
       do: true

  defp image_signature?("image/webp", <<"RIFF", _size::32, "WEBP", _rest::binary>>), do: true
  defp image_signature?(_mime, _bytes), do: false

  defp generate(model, prompt, image, opts) do
    message = Context.user([ContentPart.text(prompt), image])

    ReqLLM.generate_text(
      model,
      [message],
      Keyword.merge(opts,
        max_retries: 0,
        receive_timeout: @inference_timeout_ms,
        total_timeout: @inference_timeout_ms
      )
    )
  end

  defp response_text(response) do
    with reason when reason in [:stop, nil, :unknown] <- Response.finish_reason(response),
         text when is_binary(text) <- Response.text(response),
         true <- String.valid?(text) and String.trim(text) != "" do
      {:ok, text}
    else
      _ -> {:error, :invalid_text}
    end
  end

  defp failure(:runtime, :model_not_configured),
    do: error("image_transcription_model_not_configured")

  defp failure(:materialization, :file_too_large), do: error("image_transcription_image_invalid")
  defp failure(:materialization, _reason), do: error("image_transcription_record_unavailable")
  defp failure(:image, _reason), do: error("image_transcription_image_invalid")
  defp failure(:response, _reason), do: error("image_transcription_response_invalid")

  defp failure(stage, reason) do
    diagnostic = ErrorMessage.diagnostic_for(reason)

    code =
      cond do
        diagnostic.reason == :timeout -> "image_transcription_timeout"
        diagnostic[:http_status] in [401, 403] -> "image_transcription_authentication_failed"
        stage == :runtime -> "image_transcription_model_unsupported"
        true -> "image_transcription_request_failed"
      end

    error(code)
  end

  defp error(code), do: {:error, ActionError.execution_error(code, %{retry: false})}
end
