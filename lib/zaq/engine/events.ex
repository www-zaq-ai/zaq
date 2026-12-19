defmodule Zaq.Engine.Events do
  @moduledoc """
  Standardized Engine role event builders and dispatchers.
  """

  use Boundary, top_level?: true, deps: [Zaq, Zaq.NodeRouter], check: [aliases: true]

  alias Zaq.Event
  alias Zaq.Events.Helper

  @doc "Reserves the public answer identity for an admitted execution."
  def reserve_answer_identity(%Event{} = parent, binding, router) do
    request = Map.take(binding, [:user_message_id, :execution_id, :finalization_token])

    event =
      Event.new(request, :engine,
        actor: parent.actor,
        trace_id: parent.trace_id,
        opts: [action: :reserve_answer_identity, confidential: true]
      )

    case router.dispatch(event).response do
      {:ok, %{assistant_message_id: id}} when is_binary(id) -> {:ok, id}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_answer_reservation}
    end
  end

  @doc "Finalizes an admitted execution and checks the Engine reply before delivery."
  def finalize_incoming(%Event{} = parent, binding, outcome, router) do
    request =
      binding
      |> Map.take([:user_message_id, :execution_id, :finalization_token])
      |> Map.put(:outcome, outcome)

    event =
      Event.new(request, :engine,
        actor: parent.actor,
        trace_id: parent.trace_id,
        assigns: parent.assigns,
        opts: [action: :finalize_incoming] ++ Keyword.take(parent.opts, [:confidential])
      )

    case router.dispatch(event).response do
      {:ok, result} -> validate_finalization(result, binding)
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_persist_response, other}}
    end
  end

  @doc "Reads one authorized canonical message through the existing conversation boundary."
  @spec build_and_dispatch_canonical_message_event(String.t(), String.t(), keyword()) :: Event.t()
  def build_and_dispatch_canonical_message_event(transcript_id, message_id, opts \\ []) do
    router = Keyword.get(opts, :node_router, Zaq.NodeRouter)

    Event.new(
      %{action: :canonical_message, transcript_id: transcript_id, message_id: message_id},
      :engine,
      actor: Keyword.get(opts, :actor),
      opts: [action: :conversation, confidential: true]
    )
    |> router.dispatch()
  end

  @spec build_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_invoke_event(request, action, opts \\ []) when is_map(request) and is_atom(action) do
    Helper.build_invoke_event(:engine, request, action, opts)
  end

  @spec build_and_dispatch_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_and_dispatch_invoke_event(request, action, opts \\ [])
      when is_map(request) and is_atom(action) do
    Helper.build_and_dispatch_invoke_event(:engine, request, action, opts)
  end

  defp validate_finalization(
         %{
           conversation_id: conversation_id,
           user_message_id: user_message_id,
           assistant_message_id: answer_id,
           origin: origin,
           outcome: %{body: body} = outcome
         } = result,
         %{conversation_id: conversation_id, user_message_id: user_message_id}
       )
       when origin in [:committed, :replayed] and is_binary(body) do
    if valid_outcome?(outcome, answer_id),
      do: {:ok, result},
      else: {:error, :invalid_finalization_outcome}
  end

  defp validate_finalization(_result, _binding), do: {:error, :invalid_finalization_outcome}

  defp valid_outcome?(%{status: :completed, error: false, sources: sources}, answer_id),
    do: is_binary(answer_id) and answer_id != "" and is_list(sources)

  defp valid_outcome?(%{status: :failed, error: error?} = outcome, nil) when is_boolean(error?),
    do: is_list(Map.get(outcome, :sources, []))

  defp valid_outcome?(_outcome, _answer_id), do: false
end
