defmodule Zaq.Agent.Events do
  @moduledoc """
  Standardized Agent role event builders and dispatchers.
  """

  alias Zaq.Event
  alias Zaq.Events.Helper

  @doc "Builds a confidential Agent grant check for an already resolved Action key."
  def registered_action_grant(key, actor, opts) do
    opts =
      opts
      |> Keyword.put_new(:action, :authorize_registered_action)
      |> Keyword.put(:confidential, true)

    Event.new(%{action_key: key}, :agent, actor: actor, opts: opts)
  end

  @spec build_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_invoke_event(request, action, opts \\ []) when is_map(request) and is_atom(action) do
    Helper.build_invoke_event(:agent, request, action, opts)
  end

  @spec build_and_dispatch_invoke_event(map(), atom(), keyword()) :: Event.t()
  def build_and_dispatch_invoke_event(request, action, opts \\ [])
      when is_map(request) and is_atom(action) do
    Helper.build_and_dispatch_invoke_event(:agent, request, action, opts)
  end
end
