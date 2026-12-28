defmodule Zaq.Engine.Extension.Protocol do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    HealthRequest,
    ProtocolError,
    ZaqEnvelope,
    ZaqHello
  }

  alias Zaq.Engine.Extension.{ActionProtocol, Credentials}
  alias Zaq.System.GrpcConfig

  @version 1
  @max_request_id_bytes 128
  @handover "tls-handover.v1"
  @execution_timeout "actions.execution-timeout.v1"
  @enrollment "enrollment.v1"
  @manual "enrollment.manual.v1"
  @closure_auto "enrollment.closure.auto.v1"
  @enrollment_envelope_floor 65_536
  @licensing "licensing.v1"
  @licensing_fetch "licensing.fetch.v1"
  @licensing_envelope_floor 65_536
  @fetch_envelope_floor 98_304
  @ui "ui.v1"
  @ui_envelope_floor 65_536
  @ui_envelope_ceiling 262_144
  @capabilities ["health.v1", "actions.v1", @execution_timeout, @handover, @enrollment]

  @doc "The local encoded-envelope ceiling, also enforced by the gRPC frame limit."
  @spec max_envelope_bytes() :: pos_integer()
  def max_envelope_bytes,
    do: Application.get_env(:grpc, :max_message_length, GrpcConfig.default_max_message_bytes())

  @doc "Offers supported versions and capabilities; no operation is enabled before negotiation."
  @spec hello(String.t(), struct() | nil) :: ZaqEnvelope.t()
  def hello(id, replacement \\ nil) do
    envelope(
      id,
      {:hello,
       %ZaqHello{
         supported_versions: [@version],
         capabilities: offered_capabilities(),
         max_envelope_bytes: max_envelope_bytes(),
         action_limits: ActionProtocol.offer(max_envelope_bytes()),
         replacement: replacement
       }}
    )
  end

  @doc "Validates the gateway's correlated negotiation response and selects the smaller byte limit."
  @spec negotiate(GatewayEnvelope.t(), String.t()) :: {:ok, pos_integer()} | {:error, atom()}
  def negotiate(
        %GatewayEnvelope{
          request_id: id,
          protocol_version: @version,
          payload: {:hello, %GatewayHello{selected_version: @version} = hello}
        },
        id
      ) do
    if "health.v1" in hello.capabilities and hello.max_envelope_bytes >= 1_024 do
      {:ok, min(hello.max_envelope_bytes, max_envelope_bytes())}
    else
      {:error, :incompatible_protocol}
    end
  end

  def negotiate(_frame, _id), do: {:error, :incompatible_protocol}

  @doc "Checks whether the peer selected best-effort Action interruption."
  def execution_timeout?(%GatewayHello{capabilities: capabilities}) do
    "actions.v1" in capabilities and @execution_timeout in capabilities
  end

  @doc "Enrollment needs both Actions and opted-in execution interruption."
  def enrollment?(%GatewayHello{capabilities: capabilities} = hello),
    do: @enrollment in capabilities and execution_timeout?(hello)

  @doc "Selects manual enrollment features within the negotiated transport limits."
  def enrollment_features(hello, %{max_reply_envelope_bytes: reply_limit}, limit)
      when reply_limit >= @enrollment_envelope_floor and limit >= @enrollment_envelope_floor do
    caps = hello.capabilities

    if enrollment?(hello) do
      if(@manual in caps, do: [:manual], else: []) ++
        if(@manual in caps and @closure_auto in caps, do: [:closure_auto], else: [])
    else
      []
    end
  end

  def enrollment_features(_, _, _), do: []

  @doc "Selects license operations whose Action replies fit the negotiated envelope."
  def licensing_features(hello, %{max_reply_envelope_bytes: reply_limit}, limit)
      when reply_limit >= @licensing_envelope_floor and limit >= @licensing_envelope_floor do
    caps = hello.capabilities

    if execution_timeout?(hello) and @licensing in caps do
      [:base | fetch_feature(caps, min(reply_limit, limit))]
    else
      []
    end
  end

  def licensing_features(_, _, _), do: []

  @doc "Selects the exact UI capability and its own encoded envelope limit."
  def ui_limit(%GatewayHello{capabilities: capabilities}, limit)
      when limit >= @ui_envelope_floor do
    if Enum.count(capabilities, &(&1 == @ui)) == 1, do: ui_frame_limit(limit)
  end

  def ui_limit(_, _), do: nil

  def ui_frame_limit(limit), do: min(limit, @ui_envelope_ceiling)

  defp fetch_feature(caps, limit) when limit >= @fetch_envelope_floor,
    do: if(@licensing_fetch in caps, do: [:fetch], else: [])

  defp fetch_feature(_, _), do: []

  defp offered_capabilities do
    limit = max_envelope_bytes()
    enrollment = if limit >= @enrollment_envelope_floor, do: [@manual, @closure_auto], else: []
    licensing = if limit >= @licensing_envelope_floor, do: [@licensing], else: []
    fetch = if limit >= @fetch_envelope_floor, do: [@licensing_fetch], else: []
    ui = if limit >= @ui_envelope_floor, do: [@ui], else: []
    @capabilities ++ enrollment ++ licensing ++ fetch ++ ui
  end

  @doc "Wraps a typed enrollment request on the current negotiated stream."
  def enrollment_request(id, request), do: envelope(id, {:enrollment_request, request})

  @doc "Wraps a typed licensing request on the current negotiated stream."
  def license_request(id, request), do: envelope(id, {:license_request, request})

  @doc "Wraps a typed request for the negotiated UI exchange."
  def ui_request(id, request), do: envelope(id, {:ui_request, request})

  @doc "Validates the managed identity from the negotiated authenticated stream."
  def managed(%GatewayHello{managed_tls: managed, capabilities: capabilities}, replacement) do
    with true <- @handover in capabilities,
         %{stream_id: id, credential_generation: generation} <- managed,
         true <- Credentials.valid_id?(id) and Credentials.valid_id?(generation),
         true <-
           is_nil(replacement) or
             (replacement.credential_generation == generation and
                replacement.predecessor_stream_id != id) do
      {:ok, managed}
    else
      _ -> {:error, :incompatible_protocol}
    end
  end

  @doc "Builds a handover control envelope."
  def handover(kind, pair), do: envelope(Ecto.UUID.generate(), {kind, pair})

  @doc "Builds an in-stream liveness probe. Its identifier must be echoed by the gateway."
  @spec health_request(String.t()) :: ZaqEnvelope.t()
  def health_request(id), do: envelope(id, {:health_request, %HealthRequest{}})

  @doc "Checks decoded envelope metadata without interpreting future operation variants."
  @spec validate(GatewayEnvelope.t()) :: :ok | {:error, atom()}
  def validate(%GatewayEnvelope{request_id: id, protocol_version: @version}) do
    if bounded_id?(id), do: :ok, else: {:error, :invalid_envelope}
  end

  def validate(_frame), do: {:error, :incompatible_protocol}

  @doc "Rejects a control or operation envelope explicitly, without acknowledging execution."
  @spec reject(String.t(), atom()) :: ZaqEnvelope.t()
  def reject(id, reason) do
    code =
      case reason do
        :unsupported_operation -> :UNSUPPORTED_OPERATION
        :incompatible_protocol -> :INCOMPATIBLE_PROTOCOL
        :resource_exhausted -> :RESOURCE_EXHAUSTED
        _ -> :INVALID_ENVELOPE
      end

    envelope(if(bounded_id?(id), do: id, else: ""), {:error, %ProtocolError{code: code}})
  end

  defp bounded_id?(id),
    do: byte_size(id) in 1..@max_request_id_bytes and String.valid?(id)

  defp envelope(id, payload),
    do: %ZaqEnvelope{request_id: id, protocol_version: @version, payload: payload}
end
