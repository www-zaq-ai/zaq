defmodule Zaq.Engine.Extension.Enrollment do
  @moduledoc false

  alias Zaq.Engine.Extension.ActionProtocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    EnrollmentError,
    EnrollmentProgress,
    EnrollmentPublicIdentity,
    EnrollmentReply,
    EnrollmentRequest,
    EnrollmentStatus,
    PrepareEnrollment,
    ResumeEnrollment,
    StartEnrollment
  }

  @phases ~w(UNPREPARED PREPARED PENDING OUTCOME_UNKNOWN BINDING_WRITE_PENDING ENROLLED REJECTED)a
  @errors ~w(INVALID_ARGUMENT BUSY CONFLICT NOT_FOUND UNAVAILABLE CONFIGURATION
             PORTAL_AUTHENTICATION PORTAL_FORBIDDEN PORTAL_CONFLICT PORTAL_REJECTED
             PORTAL_TEMPORARY INVALID_BINDING RETRY_WINDOW_ELAPSED)a

  def request(:prepare, %{}), do: wrap(:prepare, %PrepareEnrollment{})
  def request(:status, %{}), do: wrap(:status, %EnrollmentStatus{})

  def request(:start, %{operation_id: id, installation_id: installation, token: token}) do
    if ActionProtocol.valid_id?(id) and ActionProtocol.valid_id?(installation) and
         valid_token?(token) do
      wrap(:start, %StartEnrollment{operation_id: id, installation_id: installation, token: token})
    else
      {:error, :invalid_argument}
    end
  end

  def request(:resume, %{operation_id: id}) do
    if ActionProtocol.valid_id?(id),
      do: wrap(:resume, %ResumeEnrollment{operation_id: id}),
      else: {:error, :invalid_argument}
  end

  def request(_, _), do: {:error, :invalid_argument}

  def result(%EnrollmentReply{outcome: {:progress, %EnrollmentProgress{phase: phase} = progress}})
      when phase in @phases do
    with true <- valid_optional_id?(progress.operation_id),
         true <- valid_optional_id?(progress.installation_id),
         {:ok, identity} <- identity(progress.identity),
         {:ok, failure} <- failure(progress.failure) do
      {:ok,
       %{
         phase: phase,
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
