defmodule Zaq.Engine.Resources.Registry do
  @moduledoc """
  Binds the `resources.query` field allowlists to Ecto schemas and access policies.
  """

  alias Zaq.Engine.Resources.Fields

  @type descriptor :: %{
          required(:key) => String.t(),
          required(:module) => module(),
          required(:public?) => boolean(),
          required(:fields) => [atom()],
          required(:search_fields) => [atom()],
          required(:filter_fields) => [atom()],
          required(:sort_fields) => [atom()],
          required(:default_sort) => atom(),
          required(:max_limit) => pos_integer()
        }

  @bindings %{
    "agent" => %{module: Zaq.Agent.ConfiguredAgent, public?: true, default_sort: :name},
    "mcp" => %{module: Zaq.Agent.MCP.Endpoint, public?: true, default_sort: :name},
    "skill" => %{module: Zaq.Agent.Skill, public?: true, default_sort: :name},
    "user" => %{
      module: Zaq.Accounts.User,
      public?: false,
      default_sort: :username,
      team_read_label: "Read all Back Office users"
    },
    "person" => %{
      module: Zaq.Accounts.Person,
      public?: false,
      default_sort: :full_name,
      team_read_label: "Read all people"
    },
    "ai_provider" => %{
      module: Zaq.System.AIProviderCredential,
      public?: false,
      default_sort: :name,
      team_read_label: "Read all AI providers"
    },
    "channel_config" => %{
      module: Zaq.Engine.ChannelConfig,
      public?: false,
      default_sort: :name,
      team_read_label: "Read all channel configurations"
    },
    "incoming_message_routing_rule" => %{
      module: Zaq.Engine.IncomingMessageRoutingRule,
      public?: false,
      default_sort: :id,
      team_read_label: "Read all incoming routing rules"
    }
  }

  @spec all() :: [descriptor()]
  def all, do: Enum.map(Fields.all(), &bind/1)

  @spec keys() :: [String.t()]
  def keys, do: Enum.map(Fields.all(), & &1.key)

  @doc "Returns descriptors eligible for type-wide Team read grants."
  def team_read_types, do: Enum.filter(all(), &Map.has_key?(&1, :team_read_label))

  @doc "Returns the canonical permission type for a resource descriptor."
  def permission_type(%{module: module}) do
    module
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  @spec get(String.t()) :: {:ok, descriptor()} | {:error, {:unknown_resource_type, String.t()}}
  def get(key) do
    with {:ok, fields} <- Fields.get(key), do: {:ok, bind(fields)}
  end

  defp bind(fields) do
    fields
    |> Map.merge(Map.fetch!(@bindings, fields.key))
    |> Map.put(:max_limit, 100)
  end

  @spec describe_all() :: [map()]
  def describe_all, do: Enum.map(all(), &describe/1)

  @spec describe(descriptor()) :: map()
  def describe(descriptor) do
    %{
      resource_type: descriptor.key,
      public: descriptor.public?,
      fields: stringify(descriptor.fields),
      search_fields: stringify(descriptor.search_fields),
      filter_fields: stringify(descriptor.filter_fields),
      sort_fields: stringify(descriptor.sort_fields),
      default_sort: to_string(descriptor.default_sort),
      max_limit: descriptor.max_limit
    }
  end

  defp stringify(fields), do: Enum.map(fields, &to_string/1)
end
