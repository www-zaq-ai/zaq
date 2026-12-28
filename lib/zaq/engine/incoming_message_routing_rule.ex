defmodule Zaq.Engine.IncomingMessageRoutingRule do
  @moduledoc """
  Persisted incoming-message routing policy.

  Rules describe the scope and destination mode for incoming communication
  messages. Engine routing resolves these rules and translates them into
  executable `%Zaq.Event{}` hops.
  At each scope, workflow rules have positive positions. The optional
  fallback has no position and follows them. A `:legacy` fallback represents
  an existing scoped assignment; `:always` represents an explicit match.
  Database-backed policy validation is shared by read-only context changesets
  and persistence-time checks, using the rule's repository prefix.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  alias Zaq.Accounts.Person
  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Channels.RetrievalChannel
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Workflows.Workflow

  @routing_modes [:agent, :none]
  @condition_modes [:legacy, :always, :workflow]
  @type t :: %__MODULE__{}

  schema "incoming_message_routing_rules" do
    belongs_to :person, Person
    belongs_to :channel_config, ChannelConfig
    belongs_to :retrieval_channel, RetrievalChannel
    belongs_to :configured_agent, ConfiguredAgent
    belongs_to :condition_workflow, Workflow, type: :binary_id

    field :topic_id, :string
    field :routing_mode, Ecto.Enum, values: @routing_modes
    field :condition_mode, Ecto.Enum, values: @condition_modes, default: :legacy
    field :position, :integer

    timestamps(type: :utc_datetime)
  end

  @fields ~w(
    person_id channel_config_id retrieval_channel_id configured_agent_id topic_id routing_mode
    condition_mode condition_workflow_id position
  )a

  @doc "Maximum number of saved rules at one exact scope, including its fallback."
  def scope_limit, do: 100

  @doc false
  def changeset(rule, attrs) do
    rule
    |> cast(attrs, @fields)
    |> normalize_topic_id()
    |> normalize_destination()
    |> validate_required([:routing_mode, :condition_mode])
    |> validate_destination()
    |> validate_scope()
    |> validate_condition()
    |> assoc_constraint(:person)
    |> assoc_constraint(:channel_config)
    |> assoc_constraint(:retrieval_channel)
    |> assoc_constraint(:configured_agent)
    |> assoc_constraint(:condition_workflow)
    |> prepare_changes(&validate_policy(&1, &1.repo))
    |> position_constraint()
    |> check_constraint(:condition_mode, name: :incoming_routing_condition_shape)
  end

  defp validate_condition(changeset) do
    case get_field(changeset, :condition_mode) do
      :legacy ->
        reject_present(changeset, :position)

      :always ->
        changeset
        |> reject_present(:position)
        |> reject_present(:condition_workflow_id)

      :workflow ->
        changeset
        |> validate_required([:position, :condition_workflow_id])
        |> validate_number(:position, greater_than: 0)

      nil ->
        changeset
    end
  end

  defp reject_present(changeset, field) do
    if is_nil(get_field(changeset, field)),
      do: changeset,
      else: add_error(changeset, field, "must be blank")
  end

  defp position_constraint(changeset) do
    field = if is_nil(get_field(changeset, :position)), do: :person_id, else: :position
    unique_constraint(changeset, field, name: :incoming_routing_scope_position_index)
  end

  defp normalize_topic_id(changeset) do
    case fetch_change(changeset, :topic_id) do
      {:ok, topic_id} when is_binary(topic_id) ->
        put_change(changeset, :topic_id, String.trim(topic_id))

      {:ok, nil} ->
        put_change(changeset, :topic_id, nil)

      :error ->
        changeset
    end
  end

  defp normalize_destination(changeset) do
    case get_field(changeset, :routing_mode) do
      :none -> put_change(changeset, :configured_agent_id, nil)
      _ -> changeset
    end
  end

  defp validate_destination(changeset) do
    case get_field(changeset, :routing_mode) do
      :agent -> validate_required(changeset, [:configured_agent_id])
      _ -> changeset
    end
  end

  defp validate_scope(changeset) do
    scope =
      Map.new([:channel_config_id, :retrieval_channel_id, :topic_id], fn key ->
        {key, get_field(changeset, key)}
      end)

    case validate_scope_shape(scope) do
      :ok -> changeset
      {:error, {field, message}} -> add_error(changeset, field, message)
    end
  end

  @doc "Validates the required and mutually exclusive routing coordinates."
  def validate_scope_shape(scope) do
    cond do
      scope[:retrieval_channel_id] && is_nil(scope[:channel_config_id]) ->
        {:error, {:channel_config_id, "is required for channel rules"}}

      scope[:topic_id] && is_nil(scope[:channel_config_id]) ->
        {:error, {:channel_config_id, "is required for topic rules"}}

      scope[:retrieval_channel_id] && scope[:topic_id] ->
        {:error, {:topic_id, "cannot be set for retrieval channel rules"}}

      true ->
        :ok
    end
  end

  @doc "Validates current agent eligibility and channel ownership without writing. Persistence rechecks the same policies."
  @spec validate_policy(Ecto.Changeset.t(), module()) :: Ecto.Changeset.t()
  def validate_policy(%{valid?: false} = changeset, _repo), do: changeset

  def validate_policy(changeset, repo) do
    changeset
    |> validate_configured_agent_eligible(repo)
    |> validate_retrieval_channel_belongs_to_config(repo)
  end

  defp validate_configured_agent_eligible(changeset, repo) do
    case {get_field(changeset, :routing_mode), get_field(changeset, :configured_agent_id)} do
      {:agent, agent_id} when not is_nil(agent_id) ->
        exists? =
          repo.exists?(
            from(agent in ConfiguredAgent,
              where:
                agent.id == ^agent_id and agent.active == true and
                  agent.conversation_enabled == true
            ),
            policy_query_opts(changeset)
          )

        if exists? do
          changeset
        else
          add_error(changeset, :configured_agent_id, "must be conversation-enabled")
        end

      _ ->
        changeset
    end
  end

  defp validate_retrieval_channel_belongs_to_config(changeset, repo) do
    channel_config_id = get_field(changeset, :channel_config_id)
    retrieval_channel_id = get_field(changeset, :retrieval_channel_id)

    if retrieval_belongs_to_connector?(
         retrieval_channel_id,
         channel_config_id,
         repo,
         policy_query_opts(changeset)
       ) do
      changeset
    else
      add_error(changeset, :retrieval_channel_id, "must belong to channel config")
    end
  end

  @doc "Checks ownership of an optional retrieval channel using the caller's repository options."
  def retrieval_belongs_to_connector?(retrieval_id, config_id, repo, opts)

  def retrieval_belongs_to_connector?(nil, _config_id, _repo, _opts), do: true
  def retrieval_belongs_to_connector?(_retrieval_id, nil, _repo, _opts), do: false

  def retrieval_belongs_to_connector?(retrieval_id, config_id, repo, opts) do
    repo.exists?(
      from(channel in RetrievalChannel,
        where: channel.id == ^retrieval_id and channel.channel_config_id == ^config_id
      ),
      opts
    )
  end

  defp policy_query_opts(changeset) do
    case Keyword.get(changeset.repo_opts, :prefix, Ecto.get_meta(changeset.data, :prefix)) do
      nil -> []
      prefix -> [prefix: prefix]
    end
  end
end
