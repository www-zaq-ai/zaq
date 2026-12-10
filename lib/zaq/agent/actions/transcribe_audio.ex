defmodule Zaq.Agent.Actions.TranscribeAudio do
  @moduledoc """
  Transcribes an authorized audio Record using the global transcription model.

  Workflows and explicitly enabled agent tools share this Action. The Record must
  carry a signed materialization handle; source handlers redeem it under trusted
  caller identity and permissions. Inline content and paths cannot bypass source
  authorization. ReqLLM owns provider routing, multipart encoding and decoding.

  Returns only `%{text: transcript}`. Errors contain fixed diagnostic codes, never
  audio, credentials or provider payloads. Inference has no automatic retries.
  Trusted callers may shorten the 30-second inference deadline with a monotonic
  millisecond `transcription_deadline`; the execution boundary owns cancellation.
  Agent-tool execution allows 60 seconds overall for source redemption and inference.
  """

  alias Jido.Action.Error, as: ActionError
  alias Jido.Action.Tool
  alias Zaq.Agent.{ErrorMessage, ProviderSpec}
  alias Zaq.Contracts.Record
  alias Zaq.Materialization
  alias Zaq.System

  @max_audio_bytes 25 * 1024 * 1024
  @audio_types ~w(audio/mp4 audio/x-m4a audio/m4a audio/mpeg audio/mp3 audio/wav audio/x-wav audio/ogg audio/opus audio/flac audio/webm)

  use Zaq.Engine.Workflows.Action,
    name: "transcribe_audio",
    description: """
    Transcribe one canonical audio Record using the globally configured model.
    Supply the Record or its opaque runtime reference, including its signed
    materialization handle. Source permissions are checked before inference.
    Accepts M4A, MP3, WAV, OGG/Opus, FLAC and WebM up to 25 MiB. Returns text.
    """,
    schema:
      Zoi.object(%{
        record: Record.zoi_type(verify_provenance: false, allow_handle_only: true)
      }),
    output_schema: Zoi.object(%{text: Zoi.string()})

  @doc "Reserves time for source materialization followed by bounded transcription."
  @spec tool_timeout_ms() :: pos_integer()
  def tool_timeout_ms, do: 60_000

  @impl Jido.Action
  def on_before_validate_params(params) when is_map(params),
    do: {:ok, Tool.convert_params_using_schema(params, schema())}

  def on_before_validate_params(params), do: {:ok, params}

  @impl Jido.Action
  def run(params, context) do
    with {:ok, %{record: record}} <- validate_params(params) do
      transcribe(record, context)
    end
  end

  defp transcribe(record, context) do
    max_bytes = max_audio_bytes(context)

    with {:runtime, {:ok, model, opts}} <-
           {:runtime,
            ProviderSpec.operation_runtime(
              System.get_transcription_model_config(),
              :transcription
            )},
         {:materialization, {:ok, materialized}} <-
           {:materialization, materialize(record, context, max_bytes)},
         {:audio, {:ok, audio, mime_type}} <-
           {:audio, audio_input(record, materialized, max_bytes)},
         {:deadline, {:ok, timeout}} <- {:deadline, remaining_timeout(context)},
         {:request, {:ok, response}} <-
           {:request,
            ReqLLM.transcribe(
              model,
              {:binary, audio, mime_type},
              Keyword.merge(opts,
                max_retries: 0,
                total_timeout: timeout,
                receive_timeout: timeout
              )
            )},
         {:response, {:ok, text}} <- {:response, transcript(response)} do
      {:ok, %{text: text}}
    else
      {stage, {:error, reason}} -> failure(stage, reason)
    end
  rescue
    _ -> error("transcription_request_failed")
  end

  defp materialize(%Record{kind: :file, materialization_handle: handle}, context, max_bytes)
       when is_binary(handle) and handle != "" do
    context = Map.put(context, :materialization_max_bytes, max_bytes)

    case Materialization.materialize(handle, context) do
      {:ok, %{record: %Record{} = record}} -> {:ok, record}
      {:error, :file_too_large} = error -> error
      _ -> {:error, :unavailable_record}
    end
  end

  defp materialize(_record, _context, _max_bytes), do: {:error, :invalid_record}

  defp audio_input(original, materialized, max_bytes) do
    mime_type = materialized.mime_type || original.mime_type
    name = materialized.name || original.name

    with true <- is_binary(name) and name != "",
         true <- mime_type in @audio_types,
         {:ok, audio} <- decode_audio(materialized, max_bytes),
         true <- byte_size(audio) > 0,
         true <- audio_signature?(mime_type, audio) do
      {:ok, audio, normalize_mime(mime_type)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_audio}
    end
  end

  defp max_audio_bytes(context) do
    opts = if context[:config], do: [config: context.config], else: []
    limit = Zaq.Config.get(:zaq, :message_trace_artifact_max_bytes, @max_audio_bytes, opts)
    if is_integer(limit) and limit > 0, do: min(limit, @max_audio_bytes), else: @max_audio_bytes
  end

  defp decode_audio(%Record{content: content, attributes: attrs}, limit)
       when is_binary(content) do
    encoding = Map.get(attrs || %{}, "encoding") || Map.get(attrs || %{}, :encoding)

    case encoding do
      "base64" when byte_size(content) <= div(limit + 2, 3) * 4 ->
        case Base.decode64(content) do
          {:ok, audio} when byte_size(audio) <= limit -> {:ok, audio}
          _ -> {:error, :invalid_audio_encoding}
        end

      nil when byte_size(content) <= limit ->
        {:ok, content}

      _ ->
        {:error, :invalid_audio_encoding_or_size}
    end
  end

  defp decode_audio(_record, _limit), do: {:error, :invalid_audio}

  defp normalize_mime(mime) when mime in ~w(audio/x-m4a audio/m4a), do: "audio/mp4"
  defp normalize_mime("audio/x-wav"), do: "audio/wav"
  defp normalize_mime("audio/mp3"), do: "audio/mpeg"
  defp normalize_mime(mime), do: mime

  defp audio_signature?(mime, <<_size::32, "ftyp", _rest::binary>>)
       when mime in ~w(audio/mp4 audio/x-m4a audio/m4a),
       do: true

  defp audio_signature?(mime, <<"OggS", _rest::binary>>)
       when mime in ~w(audio/ogg audio/opus),
       do: true

  defp audio_signature?(mime, <<"RIFF", _size::32, "WAVE", _rest::binary>>)
       when mime in ~w(audio/wav audio/x-wav),
       do: true

  defp audio_signature?(mime, <<"ID3", _rest::binary>>) when mime in ~w(audio/mpeg audio/mp3),
    do: true

  defp audio_signature?(mime, <<255, sync, _rest::binary>>)
       when mime in ~w(audio/mpeg audio/mp3) and sync >= 224,
       do: true

  defp audio_signature?("audio/flac", <<"fLaC", _rest::binary>>), do: true
  defp audio_signature?("audio/webm", <<0x1A, 0x45, 0xDF, 0xA3, _rest::binary>>), do: true
  defp audio_signature?(_mime, _bytes), do: false

  defp remaining_timeout(context) do
    now = Elixir.System.monotonic_time(:millisecond)
    timeout = min(Map.get(context, :transcription_deadline, now + 30_000) - now, 30_000)
    if timeout > 0, do: {:ok, timeout}, else: {:error, :timeout}
  end

  defp transcript(%{text: text}) when is_binary(text) do
    if String.trim(text) == "", do: {:error, :empty_transcript}, else: {:ok, text}
  end

  defp transcript(_response), do: {:error, :invalid_transcript}

  defp failure(_stage, :model_not_configured), do: error("transcription_model_not_configured")
  defp failure(:materialization, :file_too_large), do: error("transcription_audio_invalid")
  defp failure(:materialization, _), do: error("transcription_record_unavailable")
  defp failure(:audio, _), do: error("transcription_audio_invalid")
  defp failure(:response, _), do: error("transcription_response_invalid")

  defp failure(stage, reason) do
    diagnostic = ErrorMessage.diagnostic_for(reason)

    code =
      cond do
        diagnostic.reason == :timeout -> "transcription_timeout"
        diagnostic[:http_status] in [401, 403] -> "transcription_authentication_failed"
        stage == :runtime -> "transcription_model_unsupported"
        true -> "transcription_request_failed"
      end

    error(code)
  end

  defp error(code), do: {:error, ActionError.execution_error(code, %{retry: false})}
end
