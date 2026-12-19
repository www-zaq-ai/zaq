defmodule Mix.Tasks.Storage.UpgradeMounts do
  use Mix.Task

  alias Zaq.Repo
  alias Zaq.Storage.MountUpgrade.Executor

  @shortdoc "Preview or apply the explicitly offline Disk mount-identity cutover"
  @requirements ["app.config"]
  @switches [
    offline: :boolean,
    writers_stopped: :boolean,
    backup_confirmed: :boolean,
    apply: :boolean,
    expect: :string,
    lock_timeout: :integer
  ]

  @moduledoc """
  Runs only in a fresh maintenance BEAM with every application/filesystem writer
  stopped and coordinated backups retained. Starts Repo dependencies, not ZAQ.
  Flags acknowledge operator prerequisites; they cannot prove remote quiescence.

  Default is a complete read-only preview. `--apply` additionally requires
  `--expect` with that preview's fingerprint. Changed facts refuse execution.
  See `docs/operations/storage-mount-upgrade.md` for the mandatory runbook and
  postcommit Engine report publication retry.
  """

  @impl true
  def run(args) do
    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)
    validate_arguments!(opts, positional, invalid)
    refuse_live_application!()
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)

    case Repo.start_link() do
      {:ok, repo} ->
        try do
          refuse_live_application!()
          Mix.shell().info("Repo-only maintenance; ZAQ application is not started")
          perform(opts)
        after
          Supervisor.stop(repo)
        end

      {:error, _reason} ->
        Mix.raise("Cannot start an isolated maintenance Repo; use a fresh maintenance BEAM")
    end
  end

  defp validate_arguments!(opts, positional, invalid) do
    if positional != [] or invalid != [] or
         not Enum.all?(
           [:offline, :writers_stopped, :backup_confirmed],
           &(Keyword.get(opts, &1) == true)
         ) do
      Mix.raise(
        "Required: --offline --writers-stopped --backup-confirmed; preview is the default"
      )
    end

    if opts[:apply] == true and not valid_fingerprint?(opts[:expect]) do
      Mix.raise(
        "--apply requires --expect with the exact 64-character reviewed snapshot fingerprint"
      )
    end
  end

  defp valid_fingerprint?(value),
    do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp refuse_live_application! do
    if Enum.any?(Application.started_applications(), fn {app, _description, _version} ->
         app == :zaq
       end) do
      Mix.raise(
        "ZAQ application is running; stop all writers and launch a fresh maintenance BEAM"
      )
    end
  end

  defp perform(opts) do
    maintenance_opts = Keyword.put(opts, :skip_permissions, true)

    if opts[:apply] do
      case Executor.execute(opts[:expect], maintenance_opts) do
        {:ok, result} ->
          print_result(result)

        {:error, reason} ->
          Mix.raise("Cutover refused: #{inspect(reason)}; no partial cutover committed")
      end
    else
      case Executor.preview(maintenance_opts) do
        {:ok, preview} ->
          Mix.shell().info(preview.body)
          Mix.shell().info("Snapshot fingerprint: #{preview.fingerprint}")
          Mix.shell().info("Preview only; no mount bindings, revocations or report writes")

        {:error, reason} ->
          Mix.raise("Preview refused: #{inspect(reason)}")
      end
    end
  end

  defp print_result(result) do
    Mix.shell().info("Cutover recorded: #{result.run.id}; exact retry: #{result.replayed?}")
    Mix.shell().info("Original snapshot fingerprint: #{result.run.snapshot_fingerprint}")
    Mix.shell().info("Engine report intent: #{inspect(result.run.admin_report_id)}")

    case result.publication do
      {:error, _reason} ->
        Mix.shell().info(
          "Report publication pending; retry Executor.publish_saved/1 after Engine is online. Do not repeat cleanup."
        )

      publication ->
        Mix.shell().info("Report publication: #{inspect(publication)}")
    end
  end
end
