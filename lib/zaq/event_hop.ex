defmodule Zaq.EventHop do
  @moduledoc """
  Describes one routing hop for a `Zaq.Event`.

  - `destination`: target service role (`:agent`, `:channels`, `:engine`, ...)
  - `type`: dispatch mode (`:sync` or `:async`)
  - `timestamp`: hop creation time used for traceability
  - `target_node`: optional exact node name or `:only` for confidential hops
  """

  @enforce_keys [:destination, :type, :timestamp]
  defstruct [:destination, :type, :timestamp, :target_node]

  @type hop_type :: :sync | :async

  @type t :: %__MODULE__{
          destination: atom(),
          type: hop_type(),
          timestamp: DateTime.t(),
          target_node: atom() | String.t() | nil
        }

  @spec new(atom(), hop_type(), DateTime.t()) :: t()
  def new(destination, type, %DateTime{} = timestamp)
      when is_atom(destination) and type in [:sync, :async] do
    %__MODULE__{destination: destination, type: type, timestamp: timestamp}
  end
end
