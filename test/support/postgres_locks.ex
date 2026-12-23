defmodule Zaq.TestSupport.PostgresLocks do
  @moduledoc """
  Observes PostgreSQL's actual lock graph inside the caller's connection scope.
  The deadline and polling interval remain owned by the test scenario.
  """

  import ExUnit.Assertions
  alias Zaq.Repo

  def assert_blocked_by(waiter, holder, deadline, opts \\ []) do
    %{rows: [[blocked?]]} =
      Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [holder, waiter])

    unless blocked? do
      assert System.monotonic_time(:millisecond) < deadline,
             Keyword.get(opts, :message, "contender never entered a PostgreSQL lock wait")

      interval = Keyword.get(opts, :poll_interval_ms, 0)
      if interval > 0, do: Process.sleep(interval)
      assert_blocked_by(waiter, holder, deadline, opts)
    end
  end
end
