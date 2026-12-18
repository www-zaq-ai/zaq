defmodule Zaq.ResourceLifecycle.Events do
  @moduledoc """
  Builds confidential NodeRouter events for Engine-owned resource lifecycles.

  Resources are identified by `{type, id, incarnation}` and holders by `{type, id}`.
  A shared attachment supplies the same cleanup event and incarnation. An
  invocation may reuse the current incarnation already attached to its holder.
  """

  alias Zaq.Event

  @actions [
    :register_resource,
    :release_resource,
    :finish_resource_holder,
    :settle_resource_use,
    :close_resource_attachment
  ]

  @type holder :: {atom(), term()}
  @type identity :: {atom(), term()}
  @type resource :: {atom(), term(), reference() | binary()}

  defguard is_action(action) when action in @actions

  @spec register(resource(), holder(), Event.t(), [pid()], {reference(), pid()} | nil) ::
          Event.t()
  def register(resource, holder, cleanup_event, owners, invocation \\ nil) do
    event(:register_resource, %{
      resource: resource,
      holder: holder,
      cleanup_event: cleanup_event,
      owners: owners,
      invocation: invocation
    })
  end

  @spec release(resource(), holder()) :: Event.t()
  def release(resource, holder),
    do: event(:release_resource, %{resource: resource, holder: holder})

  @spec finish(holder()) :: Event.t()
  def finish(holder),
    do: event(:finish_resource_holder, %{holder: holder}, rpc_timeout_ms: 5_000)

  @spec settle(resource(), reference(), :keep | :release) :: Event.t()
  def settle(resource, invocation, outcome) do
    event(:settle_resource_use, %{resource: resource, invocation: invocation, outcome: outcome})
  end

  @spec close(identity(), holder()) :: Event.t()
  def close(identity, holder),
    do: event(:close_resource_attachment, %{identity: identity, holder: holder})

  defp event(action, request, opts \\ []) do
    authority = Zaq.Config.get(:zaq, :resource_lifecycle_engine_node, nil) || :only

    Event.new(request, :engine,
      target_node: authority,
      opts: [action: action, confidential: true] ++ opts
    )
  end
end
