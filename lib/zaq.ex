defmodule Zaq do
  @moduledoc """
  Zaq keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.
  """

  use Boundary,
    check: [out: false],
    exports: [
      Config,
      Engine.Workflows.Actions.UpdateWorkflow,
      Event,
      EventHop,
      Events.Helper,
      Events.TrustedContext,
      Helpers,
      Identity.ActorNormalizer,
      Identity.ExecutionActor,
      MapUtils,
      Utils.DateUtils,
      Utils.Map,
      Utils.ParseUtils
    ]

  @doc "Returns the common Boundary dependencies for service roles."
  @spec role_deps() :: [module()]
  def role_deps, do: [__MODULE__, Zaq.NodeRouter, Zaq.Contracts, Zaq.InternalBoundaries]
end
