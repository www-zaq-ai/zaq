defmodule Zaq.Types.WorkflowEvent do
  @moduledoc """
  Custom Ecto type that casts, dumps, and loads `%Zaq.Event{}` structs to/from
  the JSONB `source_event` column in `workflow_runs`.

  `Zaq.Event` is a plain Elixir struct and must not become an Ecto embedded
  schema — it is a cross-node routing envelope used outside of persistence.
  This type bridges it to the DB without coupling the routing layer to Ecto.

  On `load/1` (reading from DB): string-key map → `%Zaq.Event{}`
  On `dump/1` (writing to DB):   `%Zaq.Event{}` → plain serializable map
  On `cast/1` (changeset input): accepts `%Zaq.Event{}` or any map
  """

  use Ecto.Type

  alias Zaq.Contracts.Record
  alias Zaq.Event

  @impl true
  def type, do: :map

  @impl true
  def cast(%Event{} = event), do: {:ok, event}

  def cast(map) when is_map(map) do
    {:ok,
     %Event{
       request: Zaq.MapUtils.fetch_either(map, :request, "request"),
       assigns: Zaq.MapUtils.fetch_either(map, :assigns, "assigns") || %{},
       response: Zaq.MapUtils.fetch_either(map, :response, "response"),
       hops: Zaq.MapUtils.fetch_either(map, :hops, "hops") || [],
       next_hop: Zaq.MapUtils.fetch_either(map, :next_hop, "next_hop"),
       trace_id: Zaq.MapUtils.fetch_either(map, :trace_id, "trace_id"),
       opts: Zaq.MapUtils.fetch_either(map, :opts, "opts") || [],
       version: Zaq.MapUtils.fetch_either(map, :version, "version") || 1,
       actor: Zaq.MapUtils.fetch_either(map, :actor, "actor")
     }}
  end

  def cast(_), do: :error

  @impl true
  def dump(%Event{} = event) do
    map = %{
      "request" => dump_payload(event.request),
      "assigns" => dump_payload(event.assigns),
      "response" => dump_payload(event.response),
      "hops" => Enum.map(event.hops || [], &dump_hop/1),
      "next_hop" => dump_hop(event.next_hop),
      "trace_id" => event.trace_id,
      "opts" => dump_payload(event.opts),
      "version" => event.version,
      "actor" => dump_payload(event.actor)
    }

    {:ok, map}
  end

  def dump(map) when is_map(map), do: {:ok, map}
  def dump(_), do: :error

  defp dump_hop(nil), do: nil

  defp dump_hop(%Zaq.EventHop{} = hop) do
    %{
      "destination" => Atom.to_string(hop.destination),
      "type" => Atom.to_string(hop.type),
      "timestamp" => DateTime.to_iso8601(hop.timestamp)
    }
  end

  defp dump_hop(map) when is_map(map), do: map

  @doc "Converts a workflow event payload into plain data for JSONB persistence."
  @spec dump_payload(term()) :: term()
  def dump_payload(%Record{} = record), do: record |> Record.to_public_map() |> dump_payload()
  def dump_payload(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def dump_payload(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def dump_payload(%Date{} = value), do: Date.to_iso8601(value)
  def dump_payload(%Time{} = value), do: Time.to_iso8601(value)

  def dump_payload(%_struct{} = value) do
    value
    |> Map.from_struct()
    |> dump_payload()
  end

  def dump_payload(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, dump_payload(value)} end)
  end

  def dump_payload(list) when is_list(list) do
    Enum.map(list, &dump_payload/1)
  end

  def dump_payload(tuple) when is_tuple(tuple) do
    tuple
    |> Tuple.to_list()
    |> dump_payload()
  end

  def dump_payload(value), do: value

  @impl true
  def load(map) when is_map(map) do
    cast(map)
  end

  def load(_), do: :error

  @impl true
  def equal?(%Event{trace_id: t1}, %Event{trace_id: t2}), do: t1 == t2
  def equal?(a, b), do: a == b
end
