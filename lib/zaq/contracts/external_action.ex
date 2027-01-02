defmodule Zaq.Contracts.ExternalAction do
  @moduledoc """
  A reference to a specific provider Action contract approved in ZAQ.

  References survive replacement of the provider when the key, version and contract match.
  Their presence does not authorize either discovery or execution.
  """

  alias Zaq.Event

  @reference ~r/\Aexternal-action:[0-9a-f]{64}\z/

  @doc "Recognizes a persisted reference without claiming it is currently resolvable."
  def reference?(value), do: is_binary(value) and Regex.match?(@reference, value)

  @doc "Builds a confidential Engine request; the actor is supplied independently of the payload."
  def event(operation, request, actor \\ nil, opts \\ []) do
    event_opts =
      [action: :external_action, confidential: true] ++ Keyword.take(opts, [:skip_permissions])

    Event.new(Map.put(request, :operation, operation), :engine,
      actor: actor,
      opts: event_opts
    )
  end
end
