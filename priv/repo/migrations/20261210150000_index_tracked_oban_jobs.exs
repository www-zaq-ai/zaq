defmodule Zaq.Repo.Migrations.IndexTrackedObanJobs do
  use Ecto.Migration

  def change do
    create index(:oban_jobs, ["(meta->>'root_job_id')", :state, :id],
             name: :oban_jobs_tracked_root_index,
             where: "meta->>'tracking_version' = '1'"
           )

    create index(:oban_jobs, ["(meta->>'parent_job_id')"],
             name: :oban_jobs_tracked_parent_index,
             where: "meta->>'tracking_version' = '1'"
           )
  end
end
