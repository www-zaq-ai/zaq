defmodule Zaq.Engine.Resources.Fields do
  @moduledoc """
  Field allowlists shared by the Agent tool definition and Engine query validation.

  Engine checks these fields again before querying, including for direct event callers.
  """

  use Boundary, top_level?: true, deps: [], check: [aliases: true]

  @type descriptor :: %{
          required(:key) => String.t(),
          required(:fields) => [atom()],
          required(:search_fields) => [atom()],
          required(:filter_fields) => [atom()],
          required(:sort_fields) => [atom()],
          optional(atom()) => term()
        }

  @resources [
    %{
      key: "agent",
      fields:
        ~w(id name description job model enabled_tool_keys enabled_mcp_endpoint_ids enabled_skill_ids conversation_enabled strategy active inserted_at updated_at)a,
      search_fields: ~w(name description job model)a,
      filter_fields: ~w(active conversation_enabled strategy model credential_id)a,
      sort_fields: ~w(id name model active inserted_at updated_at)a
    },
    %{
      key: "mcp",
      fields: ~w(id name type status timeout_ms predefined_id inserted_at updated_at)a,
      search_fields: ~w(name type status predefined_id)a,
      filter_fields: ~w(type status predefined_id)a,
      sort_fields: ~w(id name type status inserted_at updated_at)a
    },
    %{
      key: "skill",
      fields:
        ~w(id name description provided_tool_keys allowed_tools enabled_mcp_endpoint_ids resource_root tags active inserted_at updated_at)a,
      search_fields: ~w(name description tags)a,
      filter_fields: ~w(active provided_tool_keys allowed_tools enabled_mcp_endpoint_ids tags)a,
      sort_fields: ~w(id name active inserted_at updated_at)a
    },
    %{
      key: "user",
      fields:
        ~w(id username email role_id must_change_password portal_consent inserted_at updated_at)a,
      search_fields: ~w(username email portal_consent)a,
      filter_fields: ~w(role_id must_change_password portal_consent)a,
      sort_fields: ~w(id username email inserted_at updated_at)a
    },
    %{
      key: "person",
      fields:
        ~w(id full_name email phone role status incomplete team_ids channels inserted_at updated_at)a,
      search_fields: ~w(full_name email phone role status)a,
      filter_fields: ~w(status role incomplete team_ids)a,
      sort_fields: ~w(id full_name email status inserted_at updated_at)a
    },
    %{
      key: "ai_provider",
      fields: ~w(id name provider endpoint sovereign description inserted_at updated_at)a,
      search_fields: ~w(name provider endpoint description)a,
      filter_fields: ~w(provider sovereign)a,
      sort_fields: ~w(id name provider sovereign inserted_at updated_at)a
    },
    %{
      key: "channel_config",
      fields: ~w(id name provider kind url enabled retrieval_channels inserted_at updated_at)a,
      search_fields: ~w(name provider kind url retrieval_channels)a,
      filter_fields: ~w(provider kind enabled)a,
      sort_fields: ~w(id name provider kind enabled inserted_at updated_at)a
    },
    %{
      key: "incoming_message_routing_rule",
      fields:
        ~w(id person_id channel_config_id retrieval_channel_id configured_agent_id topic_id routing_mode inserted_at updated_at)a,
      search_fields: ~w(person_id channel_config_id topic_id routing_mode)a,
      filter_fields:
        ~w(person_id channel_config_id retrieval_channel_id configured_agent_id topic_id routing_mode)a,
      sort_fields: ~w(id inserted_at updated_at)a
    },
    %{
      key: "resource_policy",
      fields: ~w(resource_type resource_id classification_level)a,
      search_fields: ~w(resource_type resource_id)a,
      filter_fields: ~w(resource_type resource_id)a,
      sort_fields: ~w(resource_type resource_id classification_level)a
    }
  ]

  @spec all() :: [descriptor()]
  def all, do: @resources

  @spec get(String.t()) :: {:ok, descriptor()} | {:error, {:unknown_resource_type, String.t()}}
  def get(key) when is_binary(key) do
    case Enum.find(@resources, &(&1.key == key)) do
      nil -> {:error, {:unknown_resource_type, key}}
      descriptor -> {:ok, descriptor}
    end
  end

  def get(key), do: {:error, {:unknown_resource_type, inspect(key)}}

  @doc "Validates output fields, filter keys, and the sort field against a resource descriptor."
  @spec validate(descriptor(), map()) :: :ok | {:error, term()}
  def validate(descriptor, params) do
    with :ok <- validate_requested_fields(descriptor, params),
         :ok <- validate_filter_fields(descriptor, params) do
      validate_sort_field(descriptor, params)
    end
  end

  defp validate_requested_fields(descriptor, params) do
    validate_field_names(descriptor.fields, Map.get(params, :fields, []), :unsupported_field)
  end

  defp validate_filter_fields(descriptor, params) do
    filters = Map.get(params, :filters, %{}) || %{}

    if is_map(filters) do
      validate_field_names(descriptor.filter_fields, Map.keys(filters), :unsupported_filter)
    else
      {:error, :invalid_filters}
    end
  end

  defp validate_sort_field(descriptor, params) do
    case Map.get(params, :sort_by) do
      nil -> :ok
      field -> validate_field_names(descriptor.sort_fields, [field], :unsupported_sort)
    end
  end

  defp validate_field_names(_allowed, [], _error), do: :ok

  defp validate_field_names(allowed, requested, error) when is_list(requested) do
    allowed_names = MapSet.new(Enum.map(allowed, &to_string/1))

    case Enum.reject(requested, &(to_string(&1) in allowed_names)) do
      [] -> :ok
      fields -> {:error, {error, Enum.map(fields, &to_string/1)}}
    end
  end

  defp validate_field_names(_allowed, _requested, error), do: {:error, error}
end
