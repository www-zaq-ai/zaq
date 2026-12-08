defmodule Zaq.Agent.ConfiguredAgent do
  @moduledoc "Schema for BO-managed custom agents."

  use Ecto.Schema
  alias Zaq.Agent.TokenBudget

  import Ecto.Changeset

  alias Zaq.Agent.Tools.Registry
  alias Zaq.System.AIProviderCredential

  @strategies ~w(react cot)
  @type t :: %__MODULE__{}

  schema "configured_agents" do
    field :name, :string
    field :description, :string
    field :job, :string
    field :model, :string
    field :temperature, :float, default: 0.0
    field :top_p, :float, default: 0.9
    field :enabled_tool_keys, {:array, :string}, default: []
    field :enabled_mcp_endpoint_ids, {:array, :integer}, default: []
    field :enabled_skill_ids, {:array, :integer}, default: []
    field :conversation_enabled, :boolean, default: false
    field :strategy, :string, default: "react"
    field :advanced_options, :map, default: %{}
    field :active, :boolean, default: true
    field :max_iterations, :integer
    field :idle_time_seconds, :integer
    field :model_max_context_tokens, :integer, default: 5_000

    field :generation_max_tokens, :integer, default: TokenBudget.default_generation_tokens()

    field :reasoning_effort, :string
    field :reasoning_budget_tokens, :integer

    belongs_to :credential, AIProviderCredential

    timestamps(type: :utc_datetime)
  end

  @required_fields ~w(name job model credential_id strategy model_max_context_tokens generation_max_tokens temperature top_p)a
  @optional_fields ~w(description enabled_tool_keys enabled_mcp_endpoint_ids enabled_skill_ids conversation_enabled advanced_options active max_iterations idle_time_seconds reasoning_effort reasoning_budget_tokens)a

  def changeset(configured_agent, attrs) do
    configured_agent
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_length(:name, min: 2, max: 255)
    |> validate_inclusion(:strategy, @strategies)
    |> validate_number(:temperature, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 2.0)
    |> validate_number(:top_p, greater_than: 0.0, less_than_or_equal_to: 1.0)
    |> validate_tool_keys()
    |> normalize_mcp_endpoint_ids()
    |> normalize_skill_ids()
    |> validate_number(:max_iterations, greater_than: 0)
    |> validate_number(:idle_time_seconds, greater_than: 0)
    |> validate_number(:model_max_context_tokens, greater_than: 0)
    |> validate_number(:generation_max_tokens, greater_than: 0)
    |> validate_number(:reasoning_budget_tokens, greater_than: 0)
    |> unique_constraint(:name)
    |> foreign_key_constraint(:credential_id)
  end

  @doc "Adds model-dependent token budget errors using already-resolved metadata."
  def validate_token_budget(changeset, model, provider) do
    changeset
    |> apply_changes()
    |> TokenBudget.errors(model, provider)
    |> Enum.reduce(changeset, fn {field, message}, changeset ->
      add_error(changeset, field, message)
    end)
  end

  defp normalize_mcp_endpoint_ids(changeset) do
    ids = get_field(changeset, :enabled_mcp_endpoint_ids) || []
    put_change(changeset, :enabled_mcp_endpoint_ids, Enum.uniq(ids))
  end

  defp normalize_skill_ids(changeset) do
    ids = get_field(changeset, :enabled_skill_ids) || []
    put_change(changeset, :enabled_skill_ids, Enum.uniq(ids))
  end

  defp validate_tool_keys(%Ecto.Changeset{data: data} = changeset) do
    keys = get_field(changeset, :enabled_tool_keys) || []
    original_keys = Map.get(data, :enabled_tool_keys) || []

    newly_unknown =
      keys
      |> Enum.uniq()
      |> Enum.reject(&(Registry.valid_tool_key?(&1) or &1 in original_keys))

    if newly_unknown == [] do
      changeset
    else
      add_error(
        changeset,
        :enabled_tool_keys,
        "contains unknown tools: #{Enum.join(newly_unknown, ", ")}"
      )
    end
  end
end
