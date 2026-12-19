defmodule Zaq.Engine.Notifications.AdminReport do
  @moduledoc """
  Immutable notification text and publication intent for a maintenance report.

  The producing domain owns its structured report and stable key. Engine stores
  the complete text in the producer transaction; publication creates ordinary
  notification logs as durable per-user receipts after that transaction commits.
  This record does not classify resources or interpret source coordinates.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Zaq.Repo

  schema "notification_admin_reports" do
    field :version, :integer, default: 1
    field :report_key, :string
    field :subject, :string
    field :body, :string
    field :status, :string, default: "pending"
    timestamps(type: :utc_datetime)
  end

  @doc "Records a version-one report or returns the identical previously recorded report."
  @spec record(String.t(), map()) :: {:ok, t()} | {:error, term()}
  def record(key, attrs) do
    changeset =
      %__MODULE__{}
      |> cast(Map.take(attrs, [:subject, :body]), [:subject, :body], empty_values: [])
      |> put_change(:report_key, key)
      |> validate_required([:report_key, :subject, :body], trim: false)
      |> unique_constraint([:version, :report_key])

    with {:ok, _inserted} <-
           Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:version, :report_key]) do
      report = Repo.get_by!(__MODULE__, version: 1, report_key: key)

      if report.subject == get_field(changeset, :subject) and
           report.body == get_field(changeset, :body),
         do: {:ok, report},
         else: {:error, :report_key_conflict}
    end
  end

  @type t :: %__MODULE__{}

  @doc "Marks an intent published after its recipient logs have been persisted in the same transaction."
  @spec mark_published(t()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def mark_published(report), do: report |> change(status: "published") |> Repo.update()
end
