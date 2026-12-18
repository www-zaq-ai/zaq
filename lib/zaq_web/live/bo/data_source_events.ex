defmodule ZaqWeb.Live.BO.DataSourceEvents do
  @moduledoc """
  Builds trusted BO context for data-source Actions and Channels events.

  BO actor identity is trusted by the LiveView boundary. Super-admin permission bypass is
  projected into allowlisted event options so downstream services do not need to inspect the
  actor map for authorization flags. New BO data-source events should treat
  `event.opts[:skip_permissions]` as the transport location for bypass decisions.
  """

  alias Jido.Action.Error.ExecutionFailureError
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias ZaqWeb.Live.BO.AI.BOActor

  @spec build(atom(), map(), map() | nil, keyword()) :: Event.t()
  def build(action, request, current_user, opts \\ []) when is_atom(action) and is_map(request) do
    build_for_role(:channels, action, request, current_user, opts)
  end

  defp build_for_role(role, action, request, current_user, opts) do
    actor = BOActor.build(current_user)

    event_opts =
      opts
      |> Keyword.get(:event_opts, [])
      |> Keyword.put(:action, action)
      |> maybe_put_skip_permissions(actor)

    Event.new(request, role,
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
    :list_documents
    |> dispatch_document_action(params, current_user, opts)
    |> document_action_response()
  end

  @doc "Creates a document or folder through the Agent role."
  def create_document(params, current_user, opts \\ []) do
    params = Map.reject(params, fn {_key, value} -> is_nil(value) end)

    case dispatch_document_action(:create_document, params, current_user, opts) do
      {:error, %ExecutionFailureError{message: message}} -> {:error, message}
      response -> response
    end
  end

  defp dispatch_document_action(action, params, current_user, opts) do
    router = Keyword.get(opts, :node_router, NodeRouter)
    event_opts = opts |> Keyword.get(:event_opts, []) |> Keyword.put(:confidential, true)

    :agent
    |> build_for_role(action, params, current_user, event_opts: event_opts)
    |> router.dispatch()
    |> Map.fetch!(:response)
  end

  defp document_action_response({:error, reason}) when not is_map(reason),
    do: {:error, %{message: inspect(reason)}}

  defp document_action_response(response), do: response

  defp maybe_put_skip_permissions(opts, %{skip_permissions: true}),
    do: Keyword.put(opts, :skip_permissions, true)

  defp maybe_put_skip_permissions(opts, _actor), do: opts
end
