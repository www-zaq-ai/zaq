defmodule Zaq.Engine.Extension.Enrollment do
  @moduledoc false

  alias Zaq.Engine.Extension.ActionProtocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    BeginManualEnrollment,
    DownloadManualRequest,
    EnrollmentError,
    EnrollmentProgress,
    EnrollmentPublicIdentity,
    EnrollmentReply,
    EnrollmentRequest,
    EnrollmentStatus,
    ImportEnrollmentResult,
    ManualRequestFile,
    PrepareEnrollment,
    ResumeEnrollment,
    StartEnrollment
  }

  @phases ~w(UNPREPARED PREPARED PENDING OUTCOME_UNKNOWN BINDING_WRITE_PENDING ENROLLED REJECTED
             MANUAL_REQUEST_READY CLOSED)a
  @errors ~w(INVALID_ARGUMENT BUSY CONFLICT NOT_FOUND UNAVAILABLE CONFIGURATION
             PORTAL_AUTHENTICATION PORTAL_FORBIDDEN PORTAL_CONFLICT PORTAL_REJECTED
             PORTAL_TEMPORARY INVALID_BINDING RETRY_WINDOW_ELAPSED)a
  @max_compact_result_bytes 12_288

  def request(:prepare, %{}), do: wrap(:prepare, %PrepareEnrollment{})
  def request(:status, %{}), do: wrap(:status, %EnrollmentStatus{})

  def request(:start, params), do: start_request(:start, StartEnrollment, params)

  def request(:begin_manual, params),
    do: start_request(:begin_manual, BeginManualEnrollment, params)

  def request(:download_manual_request, %{operation_id: id}) do
    if ActionProtocol.valid_id?(id),
      do: wrap(:download_manual_request, %DownloadManualRequest{operation_id: id}),
      else: {:error, :invalid_argument}
  end

  def request(:import_enrollment_result, %{operation_id: id, artifact: artifact}) do
    with true <- ActionProtocol.valid_id?(id),
         :ok <- validate_compact_result(artifact) do
      wrap(:import_enrollment_result, %ImportEnrollmentResult{
        operation_id: id,
        artifact: artifact
      })
    else
      false -> {:error, :invalid_argument}
      {:error, _} = error -> error
    end
  end

  def request(:resume, %{operation_id: id}) do
    if ActionProtocol.valid_id?(id),
      do: wrap(:resume, %ResumeEnrollment{operation_id: id}),
      else: {:error, :invalid_argument}
  end

  def request(_, _), do: {:error, :invalid_argument}

  defp start_request(
         kind,
         message,
         %{operation_id: id, installation_id: installation, token: token} = params
       ) do
    predecessor = Map.get(params, :expected_previous_operation_id)

    if ActionProtocol.valid_id?(id) and ActionProtocol.valid_id?(installation) and
         valid_token?(token) and valid_optional_id?(predecessor) do
      wrap(
        kind,
        struct!(message,
          operation_id: id,
          installation_id: installation,
          token: token,
          expected_previous_operation_id: predecessor
        )
      )
    else
      {:error, :invalid_argument}
    end
  end

  defp start_request(_, _, _), do: {:error, :invalid_argument}

  def allowed?(%EnrollmentRequest{operation: {kind, _}}, features)
      when kind in [:begin_manual, :download_manual_request, :import_enrollment_result],
      do: :manual in features

  def allowed?(
        %EnrollmentRequest{operation: {:start, %{expected_previous_operation_id: id}}},
        features
      )
      when not is_nil(id),
      do: :closure_auto in features

  def allowed?(_, _), do: true

  def reply(%EnrollmentReply{outcome: {:error, _}} = reply, _operation, _features),
    do: result(reply)

  def reply(
        %EnrollmentReply{
          outcome:
            {:manual_request_file,
             %ManualRequestFile{operation_id: id, artifact: <<"ZAQENR01", _::binary>> = artifact}}
        },
        {:download_manual_request, %{operation_id: id}},
        features
      )
      when byte_size(artifact) in 53..16_436 do
    if :manual in features, do: {:ok, artifact}, else: {:error, :invalid_reply}
  end

  def reply(%EnrollmentReply{outcome: {:progress, _}} = reply, {kind, _}, features)
      when kind != :download_manual_request do
    with {:ok, progress} <- result(reply),
         true <- supported_progress?(progress, features) do
      {:ok,
       Map.merge(progress, %{
         manual_supported: :manual in features,
         guarded_start: :closure_auto in features
       })}
    else
      _ -> {:error, :invalid_reply}
    end
  end

  def reply(_, _, _), do: {:error, :invalid_reply}

  def result(%EnrollmentReply{outcome: {:progress, %EnrollmentProgress{phase: phase} = progress}})
      when phase in @phases do
    with true <- valid_optional_id?(progress.operation_id),
         true <- valid_optional_id?(progress.installation_id),
         {:ok, identity} <- identity(progress.identity),
         {:ok, failure} <- failure(progress.failure) do
      {:ok,
       %{
         phase: phase,
         mode: progress.mode,
         operation_id: progress.operation_id,
         installation_id: progress.installation_id,
         identity: identity,
         portal_url: portal_url(),
         cleanup_pending: progress.cleanup_pending,
         failure: failure
       }}
    else
      _ -> {:error, :invalid_reply}
    end
  end

  def result(%EnrollmentReply{outcome: {:error, %EnrollmentError{} = error}}) do
    case failure(error) do
      {:ok, reason} -> {:error, reason}
      _ -> {:error, :invalid_reply}
    end
  end

  def result(_), do: {:error, :invalid_reply}

  defp supported_progress?(%{phase: :MANUAL_REQUEST_READY, mode: :MANUAL}, features),
    do: :manual in features

  defp supported_progress?(%{phase: :MANUAL_REQUEST_READY}, _), do: false
  defp supported_progress?(%{phase: :CLOSED}, features), do: :manual in features
  defp supported_progress?(%{mode: :MANUAL}, features), do: :manual in features
  defp supported_progress?(%{mode: mode}, _), do: mode in [nil, :MODE_UNSPECIFIED, :AUTOMATIC]

  defp validate_compact_result(artifact)
       when is_binary(artifact) and byte_size(artifact) > @max_compact_result_bytes,
       do: {:error, :signed_response_too_large}

  defp validate_compact_result(artifact) when is_binary(artifact) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/, artifact),
      do: :ok,
      else: {:error, :invalid_argument}
  end

  defp validate_compact_result(_), do: {:error, :invalid_argument}

  defp wrap(kind, operation), do: {:ok, %EnrollmentRequest{operation: {kind, operation}}}

  defp valid_token?(token) when is_binary(token) and byte_size(token) == 43 do
    case Base.url_decode64(token, padding: false) do
      {:ok, <<_::256>> = bytes} -> Base.url_encode64(bytes, padding: false) == token
      _ -> false
    end
  end

  defp valid_token?(_), do: false

  defp valid_optional_id?(nil), do: true
  defp valid_optional_id?(id), do: ActionProtocol.valid_id?(id)

  defp portal_url do
    with url when is_binary(url) <- Zaq.Config.get(:zaq, :user_portal_base_url, nil),
         {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}
         when host not in [nil, ""] <- URI.new(url) do
      url
    else
      _ -> nil
    end
  end

  defp identity(nil), do: {:ok, nil}

  defp identity(%EnrollmentPublicIdentity{public_key: key, fingerprint: fingerprint})
       when byte_size(key) == 1_952 and byte_size(fingerprint) == 96 do
    if Regex.match?(~r/\A[0-9a-f]{96}\z/, fingerprint),
      do: {:ok, %{public_key: key, fingerprint: fingerprint}},
      else: :error
  end

  defp identity(_), do: :error

  defp failure(nil), do: {:ok, nil}

  defp failure(%EnrollmentError{code: code, retry_after_seconds: delay}) when code in @errors,
    do: {:ok, %{code: code, retry_after_seconds: delay}}

  defp failure(_), do: :error
end
