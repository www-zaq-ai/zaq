defmodule Zaq.Oban.PruneTrackedJobs do
  @moduledoc "Keeps tracked job results and uniqueness records for thirty days after tree completion."

  use Oban.Worker, queue: :default, max_attempts: 3

  alias Zaq.Oban.JobTracking

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: JobTracking.prune(DateTime.add(DateTime.utc_now(), -30, :day))
end
