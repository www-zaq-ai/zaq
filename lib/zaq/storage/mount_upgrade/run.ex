defmodule Zaq.Storage.MountUpgrade.Run do
  @moduledoc """
  Immutable version-one mount-upgrade facts and their Engine report correlation.

  The offline producer calls `record/2` in its protected transaction after its
  successful binding/revocation operations. This helper atomically records facts
  and notification intent; it neither performs nor proves cleanup or quiescence.
  Publication belongs after the outer transaction commits. A clean result has no
  warning intent. Retries read saved facts rather than scanning revoked grants.

  Only explicit trusted maintenance context is accepted. This local shared-Repo
  boundary has no BO event, Action or agent-tool exposure.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Engine.Notifications
  alias Zaq.Engine.Notifications.AdminReport
  alias Zaq.Repo
  alias Zaq.Storage.MountUpgrade.Report

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "storage_mount_upgrade_runs" do
    field :version, :integer, default: 1
    field :producer_key, :string
    field :snapshot_fingerprint, :string
    field :facts, :map
    belongs_to :admin_report, AdminReport
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Records immutable producer facts and Engine intent together, without delivery or cleanup."
  @spec record(Report.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def record(%Report{} = report, opts \\ []) do
    cond do
      Keyword.get(opts, :skip_permissions) != true -> {:error, :unauthorized}
      not Report.valid?(report) -> {:error, :invalid_report}
      true -> Repo.transaction(fn -> record_result(report) end)
    end
  end

  @doc "Reads the original saved result without re-inventorying sources or permission rows."
  @spec fetch(keyword()) :: {:ok, t()} | {:error, :not_found | :unauthorized}
  def fetch(opts \\ []) do
    if Keyword.get(opts, :skip_permissions) == true do
      case Repo.get_by(__MODULE__, producer_key: Report.producer_key(), version: 1) do
        nil -> {:error, :not_found}
        run -> {:ok, run}
      end
    else
      {:error, :unauthorized}
    end
  end

  defp record_result(report) do
    case fetch(skip_permissions: true) do
      {:ok, run} -> identical_result(run, report)
      {:error, :not_found} -> insert_result(report)
    end
  end

  defp insert_result(report) do
    with {:ok, intent_id} <- record_intent(report),
         {:ok, _inserted} <-
           Repo.insert(changeset(report, intent_id),
             on_conflict: :nothing,
             conflict_target: [:producer_key, :version]
           ) do
      {:ok, run} = fetch(skip_permissions: true)
      identical_result(run, report)
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp identical_result(run, report) do
    if run.snapshot_fingerprint == report.fingerprint and run.facts == report.facts,
      do: run,
      else: Repo.rollback(:run_key_conflict)
  end

  defp record_intent(%Report{warning?: false}), do: {:ok, nil}

  defp record_intent(report) do
    with {:ok, intent} <-
           Notifications.record_admin_report(
             Report.producer_key(),
             %{subject: report.subject, body: report.body},
             skip_permissions: true
           ) do
      {:ok, intent.id}
    end
  end

  defp changeset(report, intent_id) do
    %__MODULE__{}
    |> cast(
      %{
        version: 1,
        producer_key: Report.producer_key(),
        snapshot_fingerprint: report.fingerprint,
        facts: report.facts,
        admin_report_id: intent_id
      },
      [:version, :producer_key, :snapshot_fingerprint, :facts, :admin_report_id]
    )
    |> validate_required([:version, :producer_key, :snapshot_fingerprint, :facts])
    |> validate_format(:snapshot_fingerprint, ~r/\A[0-9a-f]{64}\z/)
    |> foreign_key_constraint(:admin_report_id)
    |> unique_constraint([:producer_key, :version])
  end
end
