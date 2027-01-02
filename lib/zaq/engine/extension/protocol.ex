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
  @ui "ui.v1"
  @ui_action_bindings "ui.action-bindings.v1"
  @validation "validation.v1"
  @ui_envelope_floor 65_536
  @ui_envelope_ceiling 262_144
  @action_providers "actions.providers.v1"
  @provider_envelope_floor 65_536
  @capabilities ["health.v1", "actions.v1", @execution_timeout, @handover, @enrollment]

  @doc "The local encoded-envelope ceiling, also enforced by the gRPC frame limit."
  @spec max_envelope_bytes() :: pos_integer()
  def max_envelope_bytes,
    do: Application.get_env(:grpc, :max_message_length, GrpcConfig.default_max_message_bytes())

  @doc "Offers supported versions and capabilities; no operation is enabled before negotiation."
  @spec hello(String.t(), struct() | nil, boolean(), boolean()) :: ZaqEnvelope.t()
  def hello(id, replacement \\ nil, providers? \\ false, bindings? \\ false) do
    envelope(
      id,
      {:hello,
       %ZaqHello{
         supported_versions: [@version],
         capabilities: offered_capabilities(providers?, bindings?),
         max_envelope_bytes: max_envelope_bytes(),
         action_limits: ActionProtocol.offer(max_envelope_bytes()),
         replacement: replacement
       }}
    )
  end

  @doc "Validates the gateway's correlated negotiation response and selects the smaller byte limit."
  @spec negotiate(GatewayEnvelope.t(), String.t(), boolean(), boolean()) ::
          {:ok, pos_integer()} | {:error, atom()}
  def negotiate(frame, id, providers? \\ false, bindings? \\ false),
    do: negotiate_offer(frame, hello(id, nil, providers?, bindings?))

  @doc "Validates a response against the actual offer sent on this stream."
  def negotiate_offer(
        %GatewayEnvelope{
          request_id: id,
          protocol_version: @version,
          payload: {:hello, %GatewayHello{selected_version: @version} = hello}
        },
        %ZaqEnvelope{request_id: id, payload: {:hello, %ZaqHello{} = offer}}
      ) do
    limit = min(hello.max_envelope_bytes, offer.max_envelope_bytes)

    cond do
      "health.v1" not in hello.capabilities or limit < 1_024 ->
        {:error, :incompatible_protocol}

      invalid_provider_selection?(hello, limit, @action_providers in offer.capabilities) ->
        {:error, :invalid_envelope}

      @ui_action_bindings in hello.capabilities and
          not valid_ui_action_bindings?(hello, limit, @ui_action_bindings in offer.capabilities) ->
        {:error, :invalid_envelope}

      not valid_validation_selection?(hello, limit) ->
        {:error, :invalid_envelope}

      true ->
        {:ok, limit}
    end
  end

  def negotiate_offer(_frame, _offer), do: {:error, :incompatible_protocol}

  defp valid_validation_selection?(hello, limit) do
    ui? = @ui in hello.capabilities
    expected = if ui? or providers?(hello), do: 1, else: 0

    (not ui? or not is_nil(ui_limit(hello, limit))) and
      Enum.count(hello.capabilities, &(&1 == @validation)) == expected
  end

  defp providers?(%GatewayHello{capabilities: capabilities}),
    do: @action_providers in capabilities

  @doc "Reads the binding selection after the managed Hello has been validated."
  def ui_action_bindings?(%GatewayHello{capabilities: capabilities}),
    do: @ui_action_bindings in capabilities

  defp invalid_provider_selection?(hello, limit, offered?) do
    providers?(hello) and
      (not offered? or limit < @provider_envelope_floor or
         "actions.v1" not in hello.capabilities or
         Enum.count(hello.capabilities, &(&1 == @action_providers)) != 1)
  end

  @doc "Validates credit limits for the independent reverse direction."
  def provider_limits(hello, limits) do
    cond do
      not providers?(hello) -> {:ok, nil}
      limits.max_unreceipted_bytes <= 4_194_304 -> {:ok, limits}
      true -> {:error, :invalid_envelope}
    end
  end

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

  @doc "Selects the exact UI capability and its own encoded envelope limit."
  def ui_limit(%GatewayHello{capabilities: capabilities}, limit)
      when limit >= @ui_envelope_floor do
    if Enum.count(capabilities, &(&1 == @ui)) == 1, do: ui_frame_limit(limit)
  end

  def ui_limit(_, _), do: nil

  def ui_frame_limit(limit), do: min(limit, @ui_envelope_ceiling)

  defp valid_ui_action_bindings?(hello, limit, offered?) do
    offered? and providers?(hello) and not is_nil(ui_limit(hello, limit)) and
      Enum.count(hello.capabilities, &(&1 == @ui_action_bindings)) == 1 and
      match?({:ok, _}, managed(hello, nil))
  end

  defp offered_capabilities(providers?, bindings?) do
    limit = max_envelope_bytes()
    enrollment = if limit >= @enrollment_envelope_floor, do: [@manual, @closure_auto], else: []
    ui = if limit >= @ui_envelope_floor, do: [@ui], else: []

    providers =
      if providers? and limit >= @provider_envelope_floor, do: [@action_providers], else: []

    bindings = if bindings? and ui != [] and providers != [], do: [@ui_action_bindings], else: []

    @capabilities ++ enrollment ++ ui ++ providers ++ bindings ++ validation_offer(ui, providers)
  end

  defp validation_offer([], []), do: []
  defp validation_offer(_ui, _providers), do: [@validation]

  @doc "Wraps a message in the negotiated outbound Action exchange."
  def provider_frame(id, kind, message)
      when kind in [:provider_action_request, :provider_action_receipt],
      do: envelope(id, {kind, message})

  @doc "Wraps a typed enrollment request on the current negotiated stream."
  def enrollment_request(id, request), do: envelope(id, {:enrollment_request, request})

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
