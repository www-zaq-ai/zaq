defmodule Zaq.Event do
  @moduledoc """
  Canonical cross-node envelope used by `Zaq.NodeRouter.dispatch/1`.

  Payload structs (for example `%Zaq.Engine.Messages.Incoming{}` and
  `%Zaq.Engine.Messages.Outgoing{}`) travel inside this envelope as
  `request` and `response`.

  Routing contract:

  - `next_hop` defines the active destination role + hop type.
  - `hops` records consumed hops in execution order.
  - `assigns` carries side-channel routing metadata across hops.
  - `opts` carries action-specific routing options.
  - Application code may supply `opts[:workflow_execution]` to override a
    matching workflow trigger's execution settings. Keep these options in
    the server-built envelope; never copy them from external input.
  - Trusted `opts[:confidential] == true` excludes the entire envelope from
    observer/workflow broadcasts and payload-bearing async diagnostics. Routing
    still executes normally. Callers must propagate this option to child events.
  - `opts[:track_dispatch] == true` on an async hop returns its local router worker
    PID in `assigns[:async_task_pid]`, or `{:error, :dispatch_unavailable}` on task
    admission failure. This is dispatch evidence, not execution success.
  """

  alias Zaq.EventHop

  @enforce_keys [:request, :next_hop]
  defstruct [
    :request,
    assigns: %{},
    response: nil,
    hops: [],
    next_hop: nil,
    trace_id: nil,
    opts: [],
    version: 1,
    actor: nil,
    name: nil
  ]

  @type t :: %__MODULE__{
          request: term(),
          assigns: map(),
          response: term() | nil,
          hops: [EventHop.t()],
          next_hop: EventHop.t(),
          trace_id: String.t() | nil,
          opts: keyword(),
          version: integer(),
          actor: term() | nil,
          name: atom() | nil
        }

  @spec new(term(), atom(), keyword()) :: t()
  def new(request, destination, opts \\ []) when is_atom(destination) and is_list(opts) do
    hop_type = Keyword.get(opts, :type, :sync)
    timestamp = Keyword.get(opts, :timestamp, DateTime.utc_now())
    trace_id = Keyword.get(opts, :trace_id, Ecto.UUID.generate())
    actor = Keyword.get(opts, :actor)
    event_opts = Keyword.get(opts, :opts, [])
    version = Keyword.get(opts, :version, 1)
    name = Keyword.get(opts, :name)
    assigns = Keyword.get(opts, :assigns, %{})

    %__MODULE__{
      request: request,
      assigns: assigns,
      next_hop: %{
        EventHop.new(destination, hop_type, timestamp)
        | target_node: opts[:target_node]
      },
      trace_id: trace_id,
      opts: event_opts,
      version: version,
      actor: actor,
      name: name
    }
  end
end
