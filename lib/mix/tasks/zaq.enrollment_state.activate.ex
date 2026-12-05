defmodule Mix.Tasks.Zaq.EnrollmentState.Activate do
  @moduledoc "Activates protected Gateway enrollment storage with the application stopped."

  use Mix.Task

  alias Zaq.System.EnrollmentState

  @shortdoc "Activates the protected enrollment store during an offline cutover"

  @impl Mix.Task
  def run(args) do
    source =
      case args do
        ["--drained", "fresh"] -> :fresh
        ["--drained", "migrate"] -> :migrate
        _ -> Mix.raise("Usage: mix zaq.enrollment_state.activate --drained fresh|migrate")
      end

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Zaq.Repo.start_link()

    case EnrollmentState.activate(source) do
      :ok -> Mix.shell().info("Protected Gateway enrollment store is active.")
      {:error, reason} -> Mix.raise("Enrollment activation failed: #{reason}")
    end
  end
end
