defmodule ZaqWeb.Live.BO.DataSourceEvents do
  @moduledoc """
  Builds trusted BO context for data-source Actions and Channels events.

  BO actor identity is trusted by the LiveView boundary. Super-admin permission bypass is
  projected into allowlisted event options so downstream services do not need to inspect the
  actor map for authorization flags. New BO data-source events should treat
  `event.opts[:skip_permissions]` as the transport location for bypass decisions.
  """

  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias ZaqWeb.Live.BO.AI.BOActor

  @spec build(atom(), map(), map() | nil, keyword()) :: Event.t()
  def build(action, request, current_user, opts \\ []) when is_atom(action) and is_map(request) do
    actor = BOActor.build(current_user)

    event_opts =
      opts
      |> Keyword.get(:event_opts, [])
      |> Keyword.put(:action, action)
      |> maybe_put_skip_permissions(actor)

    Event.new(request, :channels,
      opts: event_opts,
      actor: actor
    )
  end

  @spec build_and_dispatch(atom(), map(), map() | nil, keyword()) :: Event.t()
  def build_and_dispatch(action, request, current_user, opts \\ []) do
    action
    |> build(request, current_user, opts)
    |> NodeRouter.dispatch()
  end

  @doc "Lists one document page with the authenticated BO user's identity."
  def list_documents(params, current_user, opts \\ []) do
    actor = BOActor.build(current_user)

    context = %{
      actor: actor,
      node_router: Keyword.get(opts, :node_router, NodeRouter),
      event_opts: maybe_put_skip_permissions(Keyword.get(opts, :event_opts, []), actor)
    }

    # NodeRouter owns the timeout for synchronous BO data-source requests.
    Jido.Exec.run(ListDocuments, params, context, timeout: 0, max_retries: 0)
  end

  defp maybe_put_skip_permissions(opts, %{skip_permissions: true}),
    do: Keyword.put(opts, :skip_permissions, true)

  defp maybe_put_skip_permissions(opts, _actor), do: opts
end
