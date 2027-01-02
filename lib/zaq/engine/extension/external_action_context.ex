defmodule Zaq.Engine.Extension.ExternalActionContext do
  @moduledoc """
  Projects trusted ZAQ Action provenance into the external execution context.
  Arguments, grants, callbacks and arbitrary metadata never participate.
  """

  alias Zaq.Contracts.ActionInvocation
  alias Zaq.Engine.Extension.{ActionProtocol, ProviderSchema, Rpc.Gateway.V1}
  alias Zaq.Identity.ExecutionActor

  @source %{
    agent: :EXECUTION_SOURCE_AGENT,
    workflow: :EXECUTION_SOURCE_WORKFLOW,
    schedule: :EXECUTION_SOURCE_SCHEDULE,
    back_office: :EXECUTION_SOURCE_BACK_OFFICE,
    system: :EXECUTION_SOURCE_SYSTEM
  }
  @actor_type %{
    person: :ACTOR_TYPE_PERSON,
    bo_user: :ACTOR_TYPE_BO_USER,
    channel_subject: :ACTOR_TYPE_CHANNEL_SUBJECT,
    anonymous: :ACTOR_TYPE_ANONYMOUS,
    system: :ACTOR_TYPE_SYSTEM
  }
  @provenance ~w(conversation_id execution_id user_message_id channel_provider channel_config_id channel_id
                 thread_id message_id workflow_id workflow_run_id workflow_step_id workflow_step_name
                 schedule_id)a

  @doc "Builds a wire context from a separately authorized actor and trusted facts."
  def project(actor, source, lineage, provenance)
      when is_map(lineage) and not is_struct(lineage) and is_map(provenance) and
             not is_struct(provenance) do
    with {:ok, actor} <- ExecutionActor.validate(actor),
         {:ok, {kind, identity}} <- ExecutionActor.identity(actor),
         {:ok, execution_source} <- Map.fetch(@source, source),
         {:ok, invocation} <- invocation(lineage) do
      fields =
        provenance
        |> Map.take(@provenance)
        |> Map.new(fn {key, value} -> {key, identifier(value, 256)} end)
        |> Map.merge(invocation)
        |> Map.merge(%{
          actor_type: Map.fetch!(@actor_type, kind),
          actor_id: actor_id(kind, identity, actor),
          configured_agent_id: identifier(actor[:configured_agent_id], 256),
          execution_source: execution_source,
          is_dm: boolean(provenance[:is_dm]),
          workflow_step_index: uint32(provenance[:workflow_step_index])
        })

      context = struct!(V1.ExternalActionContext, fields)

      if byte_size(V1.ExternalActionContext.encode(context)) <= 4_096,
        do: {:ok, context},
        else: {:error, :invalid_argument}
    else
      _ -> {:error, :invalid_argument}
    end
  end

  def project(_, _, _, _), do: {:error, :invalid_argument}

  defp invocation(lineage) do
    id = lineage[:tool_call_id]

    path =
      case lineage[:tool_invocation_path] do
        nil -> []
        supplied -> supplied
      end

    if path == [] or valid_path?(path, id) do
      {:ok,
       %{
         request_id: identifier(lineage[:request_id], 256),
         run_id: identifier(lineage[:run_id], 256),
         tool_call_id: identifier(id, 1_024),
         tool_invocation_path: path
       }}
    else
      {:error, :invalid_argument}
    end
  end

  defp valid_path?([root | segments] = path, id) when length(segments) <= 15 do
    ProviderSchema.text?(root, 256) and ProviderSchema.text?(id, 1_024) and
      Enum.all?(segments, &ActionProtocol.valid_id?/1) and ActionInvocation.valid_path?(path, id)
  end

  defp valid_path?(_, _), do: false

  defp actor_id(:person, id, _actor), do: identifier(id, 256)
  defp actor_id(:bo_user, _subject, actor), do: identifier(actor[:user_id], 256)
  # A non-Person subject can contain raw provider or sender identifiers.
  defp actor_id(_kind, _subject, _actor), do: nil

  defp identifier(value, limit) when is_integer(value),
    do: identifier(Integer.to_string(value), limit)

  defp identifier(value, limit), do: if(ProviderSchema.text?(value, limit), do: value)
  defp boolean(value) when is_boolean(value), do: value
  defp boolean(_), do: nil
  defp uint32(value) when value in 0..4_294_967_295, do: value
  defp uint32(_), do: nil
end
