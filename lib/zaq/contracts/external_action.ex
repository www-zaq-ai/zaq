defmodule Zaq.Contracts.ExternalAction do
  @moduledoc """
  A reference to a specific provider Action contract approved in ZAQ.

  References survive reconnect within the same operator-bound trust epoch.
  Their presence does not authorize either discovery or execution.
  """

  alias Zaq.Event

  @prefix "external-action:"
  @reference ~r/\Aexternal-action:[0-9a-f]{64}\z/

  @doc "Derives a stable local reference without interning provider-supplied strings."
  def reference(owner, key, version, contract) do
    digest =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({owner, key, version, contract}, [:deterministic])
      )

    @prefix <> Base.encode16(digest, case: :lower)
  end

  @doc "Recognizes a persisted reference without claiming it is currently resolvable."
  def reference?(value), do: is_binary(value) and Regex.match?(@reference, value)

  @doc "Identifies keys whose resolution belongs to the Extension catalog."
  def catalog_key?("gateway." <> _), do: true
  def catalog_key?("gateway_" <> _), do: true
  def catalog_key?(@prefix <> _), do: true
  def catalog_key?(_value), do: false

  @doc "Builds a confidential Engine request; the actor is supplied independently of the payload."
  def event(operation, request, actor \\ nil) do
    Event.new(Map.put(request, :operation, operation), :engine,
      actor: actor,
      opts: [action: :external_action, confidential: true]
    )
  end
end
