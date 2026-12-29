defmodule Zaq.Engine.Messages.Incoming do
  @moduledoc """
  Canonical inbound message payload struct.

  Every channel adapter (Mattermost, Slack, HTTP, etc.) must map its transport-specific
  payload to this struct before passing a message to any ZAQ component (Pipeline, Bridge,
  Conversations, etc.). Nothing inside ZAQ should depend on adapter-specific envelope types.

  Use `new/1` as the canonical constructor. It normalizes payload shape and injects
  telemetry dimensions into metadata so pipeline callers do not need to build telemetry
  maps manually.

  For cross-node routing, this struct is wrapped by `%Zaq.Event{request: %Incoming{...}}`.
  """

  alias Zaq.Contracts.Record
  alias Zaq.Engine.Messages.ConversationIdentity
  alias Zaq.Engine.Messages.Incoming.RoutingContext
  alias Zaq.Identity.ActorNormalizer

  @enforce_keys [:content, :channel_id, :provider]

  defstruct [
    :content,
    :channel_id,
    :author_id,
    :author_name,
    :thread_id,
    :message_id,
    :reply_to_message_id,
    :provider,
    :person,
    attachments: [],
    routing_context: %RoutingContext{},
    is_dm: false,
    metadata: %{},
    content_filter: []
  ]

  @type t :: %__MODULE__{
          content: String.t() | nil,
          channel_id: String.t(),
          author_id: String.t() | nil,
          author_name: String.t() | nil,
          thread_id: String.t() | nil,
          message_id: String.t() | nil,
          reply_to_message_id: String.t() | nil,
          provider: atom() | String.t(),
          person: map() | nil,
          attachments: [Record.t()],
          routing_context: RoutingContext.t(),
          is_dm: boolean(),
          metadata: map(),
          content_filter: [String.t()]
        }

  @doc "Builds the canonical incoming payload and injects telemetry dimensions into metadata."
  @spec new(map()) :: t()
  def new(attrs) when is_map(attrs) do
    metadata = normalize_metadata(Map.get(attrs, :metadata) || Map.get(attrs, "metadata"))
    routing_context = normalize_routing_context(attrs, metadata)

    incoming = %__MODULE__{
      content: fetch_required!(attrs, :content),
      channel_id: attrs |> fetch_required!(:channel_id) |> ConversationIdentity.normalize(),
      provider: fetch_required!(attrs, :provider),
      attachments: fetch_optional(attrs, :attachments),
      author_id: fetch_optional(attrs, :author_id),
      author_name: fetch_optional(attrs, :author_name),
      thread_id: attrs |> fetch_optional(:thread_id) |> ConversationIdentity.normalize(),
      message_id: attrs |> fetch_optional(:message_id) |> ConversationIdentity.normalize(),
      reply_to_message_id:
        attrs |> fetch_optional(:reply_to_message_id) |> ConversationIdentity.normalize(),
      person: normalize_person(fetch_optional(attrs, :person)),
      routing_context: routing_context,
      is_dm: fetch_optional(attrs, :is_dm) == true,
      content_filter: normalize_content_filter(fetch_optional(attrs, :content_filter)),
      metadata: metadata
    }

    incoming
    |> normalize_content()
    |> put_telemetry_dimensions(attrs)
  end

  @doc "Canonicalizes blank attachment-only content without altering nonblank text."
  @spec normalize_content(t()) :: t()
  def normalize_content(%__MODULE__{content: content, attachments: attachments} = incoming) do
    {content, attachments} = normalize_content(content, attachments)
    %{incoming | content: content, attachments: attachments}
  end

  @doc "Normalizes content and attachment fields before constructing an incoming message."
  @spec normalize_content(term(), term()) :: {term(), [Record.t()]}
  def normalize_content(content, attachments) do
    attachments = normalize_attachments(attachments)

    if blank_content?(content) do
      valid_attachments = Enum.filter(attachments, &valid_attachment?/1)
      content = if valid_attachments == [], do: content, else: ""
      {content, valid_attachments}
    else
      {content, attachments}
    end
  end

  @doc "Checks canonical incoming payloads for text or at least one attachment."
  @spec valid_content?(t()) :: boolean()
  def valid_content?(%__MODULE__{content: content, attachments: attachments}) do
    text_present?(content) or (content == "" and match?([_ | _], attachments))
  end

  @doc "Returns whether the given content contains any non-whitespace text."
  @spec text_present?(term()) :: boolean()
  def text_present?(content), do: is_binary(content) and String.trim(content) != ""

  defp blank_content?(nil), do: true
  defp blank_content?(content), do: is_binary(content) and not text_present?(content)

  @doc "Returns the ZAQ Person ID carried by the incoming message, if resolved."
  @spec person_id(t()) :: integer() | nil
  def person_id(%__MODULE__{person: person}), do: ActorNormalizer.person_id(%{person: person})

  @doc "Returns resolved team IDs from the incoming message person payload."
  @spec team_ids(t()) :: [integer()]
  def team_ids(%__MODULE__{person: person}), do: ActorNormalizer.team_ids(%{person: person})

  @doc "Describes the fact keys and value types available to routing conditions."
  @spec routing_fact_types() :: map()
  def routing_fact_types do
    boolean_facts = Map.new(RoutingContext.chat_evidence_fields(), &{&1, :boolean})

    Map.merge(boolean_facts, %{
      "has_text" => :boolean,
      "has_attachments" => :boolean,
      "conversation_type" => {:enum, ~w(one_to_one room recipient_addressed)},
      "attachment_mime_types" => :string_list,
      "attachment_media_categories" => :string_list
    })
  end

  @doc "Projects normalized routing facts and known attachment classifications without exposing content."
  @spec routing_facts(t()) :: map()
  def routing_facts(%__MODULE__{
        content: content,
        routing_context: context,
        attachments: attachments
      }) do
    context = RoutingContext.normalize(context)

    {mime_types, categories} =
      attachments |> Enum.map(&attachment_classification/1) |> Enum.unzip()

    facts =
      Map.merge(context.chat_evidence, %{
        "has_text" => text_present?(content),
        "has_attachments" => attachments != [],
        "attachment_mime_types" => known_values(mime_types),
        "attachment_media_categories" => known_values(categories)
      })

    case context.conversation_type do
      nil -> facts
      type -> Map.put(facts, "conversation_type", Atom.to_string(type))
    end
  end

  defp attachment_classification(%Record{mime_type: type, attributes: attributes}) do
    case normalized_mime_type(type) do
      {mime_type, category} -> {mime_type, category}
      nil -> {nil, known_media_category(attributes)}
    end
  end

  defp normalized_mime_type(type) when is_binary(type) do
    [base | _parameters] = String.split(type, ";", parts: 2)
    mime_type = base |> String.trim() |> String.downcase()

    case Regex.run(~r/\A([a-z0-9!#$&^_.+-]+)\/[a-z0-9!#$&^_.+-]+\z/, mime_type) do
      [_, category] -> {mime_type, category}
      nil -> nil
    end
  end

  defp normalized_mime_type(_), do: nil

  defp known_media_category(%{"media_kind" => kind}) when kind in ~w(image audio video), do: kind
  defp known_media_category(_), do: nil

  defp known_values(values), do: values |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

  defp put_telemetry_dimensions(%__MODULE__{} = incoming, attrs) do
    dimensions = build_telemetry_dimensions(incoming, attrs)

    metadata =
      incoming.metadata
      |> Map.put("telemetry_dimensions", dimensions)

    %{incoming | metadata: metadata}
  end

  defp build_telemetry_dimensions(%__MODULE__{} = incoming, attrs) do
    provider = normalize_channel_type(incoming.provider)
    channel_config_id = resolve_channel_config_id(incoming, attrs)
    retrieval_channel_id = resolve_retrieval_channel_id(incoming, attrs)

    %{
      "channel_type" => provider,
      "channel_config_id" => channel_config_id,
      "retrieval_channel_id" => retrieval_channel_id,
      "provider" => to_string(incoming.provider),
      "channel_id" => incoming.channel_id
    }
  end

  defp resolve_channel_config_id(%__MODULE__{routing_context: context}, attrs) do
    value =
      context.channel_config_id ||
        fetch_optional(attrs, :channel_config_id) ||
        Map.get(attrs, "channel_config_id")

    normalize_channel_config_id(value)
  end

  defp resolve_retrieval_channel_id(%__MODULE__{routing_context: context}, attrs) do
    value = context.retrieval_channel_id || fetch_optional(attrs, :retrieval_channel_id)
    normalize_channel_config_id(value)
  end

  defp normalize_channel_config_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> "unknown"
      val -> val
    end
  end

  defp normalize_channel_config_id(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_channel_config_id(_), do: "unknown"

  defp normalize_channel_type(:web), do: "bo"
  defp normalize_channel_type(:email), do: "email:imap"
  defp normalize_channel_type(provider) when is_atom(provider), do: Atom.to_string(provider)

  defp normalize_channel_type(provider) when is_binary(provider) do
    case provider do
      "web" -> "bo"
      "email" -> "email:imap"
      other -> other
    end
  end

  defp normalize_channel_type(_), do: "api"

  defp normalize_metadata(metadata) when is_map(metadata), do: metadata
  defp normalize_metadata(_), do: %{}

  defp normalize_routing_context(attrs, metadata) do
    attrs
    |> fetch_optional(:routing_context)
    |> maybe_merge_legacy_routing_context(attrs, metadata)
    |> RoutingContext.normalize()
  end

  defp maybe_merge_legacy_routing_context(nil, attrs, metadata) do
    %{
      channel_config_id:
        fetch_optional(attrs, :channel_config_id) ||
          Map.get(metadata, "channel_config_id") || Map.get(metadata, :channel_config_id),
      retrieval_channel_id:
        fetch_optional(attrs, :retrieval_channel_id) ||
          Map.get(metadata, "retrieval_channel_id") || Map.get(metadata, :retrieval_channel_id)
    }
  end

  defp maybe_merge_legacy_routing_context(context, _attrs, _metadata), do: context

  defp normalize_person(person), do: ActorNormalizer.person(%{person: person})

  defp normalize_attachments(attachments) when is_list(attachments),
    do: Enum.filter(attachments, &match?(%Record{}, &1))

  defp normalize_attachments(_), do: []

  defp valid_attachment?(%Record{id: id, kind: kind}),
    do: text_present?(id) and is_atom(kind) and not is_nil(kind)

  defp valid_attachment?(_), do: false

  defp normalize_content_filter(list) when is_list(list) do
    Enum.filter(list, &is_binary/1)
  end

  defp normalize_content_filter(_), do: []

  defp fetch_required!(attrs, key) do
    if Map.has_key?(attrs, key) || Map.has_key?(attrs, Atom.to_string(key)) do
      fetch_optional(attrs, key)
    else
      raise ArgumentError, "missing required key #{inspect(key)} for Incoming.new/1"
    end
  end

  defp fetch_optional(attrs, key) when is_map(attrs) and is_atom(key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end
end
