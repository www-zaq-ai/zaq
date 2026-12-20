defmodule Zaq.Engine.Events do
  @moduledoc """
  Standardized Engine role event builders and dispatchers.
  """

  use Boundary, top_level?: true, deps: [Zaq, Zaq.NodeRouter], check: [aliases: true]

  alias Zaq.Event
  alias Zaq.Events.Helper

  @doc "Builds a confidential Engine policy-administration event with trusted actor identity."
  @spec build_resource_policy_event(atom(), map(), map() | nil) :: Event.t()
  def build_resource_policy_event(action, request, actor)
      when action in [
             :read_resource_policies,
             :create_resource_policy,
             :update_resource_policy,
             :read_confidentiality_defaults,
             :update_confidentiality_defaults,
             :list_resource_policy_visibility,
             :grant_resource_policy_visibility,
             :revoke_resource_policy_visibility
           ] and is_map(request) do
    Event.new(request, :engine, actor: actor, opts: [action: action, confidential: true])
  end

  @doc "Builds the server-side Back Office policy query with a trusted BO actor."
  def build_resource_policy_query_event(request, actor) when is_map(request) do
    request = Map.merge(request, %{mode: "query", resource_type: "resource_policy"})

    Event.new(request, :engine,
      actor: actor,
      opts: [action: :query_resource_policies, confidential: true]
    )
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
end
