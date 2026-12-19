defmodule Zaq.Engine.Messages.Outgoing do
  @moduledoc """
  Canonical outbound message payload struct.

  Produced by configured-agent execution and by the Notification center.
  Delivered through `Zaq.NodeRouter.dispatch/1` to `Zaq.Channels.Api`
  (action `:deliver_outgoing`), which resolves the provider bridge
  and calls `bridge.send_reply/2`.

  Nothing inside ZAQ should depend on adapter-specific envelope types — all outbound
  delivery flows through this struct.

  `thread_anchor` is the opaque prior-thread anchor resolved by the notification
  center (string keys: `"message_id"`, `"references"`, `"thread_id"`). It is
  interpreted only by the provider bridge; bridges that do not thread ignore it.

  For cross-node routing, this struct is typically carried in `%Zaq.Event.response`.
  """

  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Messages.Incoming.RoutingContext

  @answer_fields ~w(sources error error_type error_recovery error_retryable reason suppressed)a
  @finalization_keys ~w(answer conversation_id user_message_id persisted_assistant_message_id trace_artifacts)a ++
                       @answer_fields
  @finalization_keys Enum.flat_map(@finalization_keys, &[&1, Atom.to_string(&1)])

  @enforce_keys [:body, :channel_id, :provider]

  defstruct [
    :body,
    :channel_id,
    :thread_id,
    :author_id,
    :author_name,
    :provider,
    :in_reply_to,
    :thread_anchor,
    routing_context: %RoutingContext{},
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          body: String.t(),
          channel_id: String.t(),
          thread_id: String.t() | nil,
          author_id: String.t() | nil,
          author_name: String.t() | nil,
          provider: atom() | String.t(),
          in_reply_to: String.t() | integer() | nil,
          thread_anchor: map() | nil,
          routing_context: RoutingContext.t() | nil,
          metadata: map()
        }

  @doc """
  Builds an `%Outgoing{}` from an `%Incoming{}` and the pipeline result map.

  Copies routing fields (channel_id, thread_id, author_id, author_name, provider) from
  the incoming message, sets `body` from `result.answer`, and stores the full result map
  in `metadata` (answer, confidence_score, latency_ms, tokens, error).
  """
  @spec from_pipeline_result(Incoming.t(), map()) :: t()
  def from_pipeline_result(%Incoming{} = incoming, result) when is_map(result) do
    %__MODULE__{
      body: result.answer,
      channel_id: incoming.channel_id,
      thread_id: incoming.thread_id,
      author_id: incoming.author_id,
      author_name: incoming.author_name,
      provider: incoming.provider,
      in_reply_to: incoming.message_id,
      routing_context: incoming.routing_context,
      metadata:
        incoming.metadata
        |> Map.merge(result)
        |> put_person(incoming.person)
    }
  end

  @doc "Binds the Engine reservation, rejecting a conflicting public reply identity."
  @spec bind_answer_identity(t(), String.t()) :: {:ok, t()} | {:error, atom()}
  def bind_answer_identity(%__MODULE__{} = outgoing, id) do
    existing = [
      outgoing.metadata[:assistant_message_id],
      outgoing.metadata["assistant_message_id"]
    ]

    with {:ok, ^id} <- Ecto.UUID.cast(id),
         true <- Enum.all?(existing, &(is_nil(&1) or &1 == id)) do
      metadata =
        outgoing.metadata
        |> Map.delete("assistant_message_id")
        |> Map.put(:assistant_message_id, id)

      {:ok, %{outgoing | metadata: metadata}}
    else
      false -> {:error, :answer_identity_conflict}
      _ -> {:error, :invalid_answer_reservation}
    end
  end

  @doc """
  Applies a validated Engine reply to a reserved envelope.

  The reserved identity is retained even when there is no saved answer. The reply
  replaces stale answer fields and private trace artifacts without changing routing.
  """
  @spec with_finalization(t(), map()) :: {:ok, t()} | {:error, :answer_identity_conflict}
  def with_finalization(
        %__MODULE__{metadata: %{assistant_message_id: reserved}} = outgoing,
        %{
          assistant_message_id: answer_id,
          conversation_id: conversation_id,
          user_message_id: user_message_id,
          outcome: %{body: body} = answer
        }
      )
      when is_nil(answer_id) or answer_id == reserved do
    metadata =
      outgoing.metadata
      |> Map.drop(@finalization_keys)
      |> Map.merge(Map.take(answer, @answer_fields))
      |> Map.merge(%{
        answer: body,
        conversation_id: conversation_id,
        user_message_id: user_message_id,
        persisted_assistant_message_id: answer_id
      })

    {:ok, %{outgoing | body: body, metadata: metadata}}
  end

  def with_finalization(%__MODULE__{}, _finalization), do: {:error, :answer_identity_conflict}

  defp put_person(metadata, nil), do: metadata
  defp put_person(metadata, person), do: Map.put(metadata, :person, person)
end
