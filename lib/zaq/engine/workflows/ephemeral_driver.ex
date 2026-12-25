defmodule Zaq.Engine.Workflows.EphemeralDriver do
  @moduledoc """
  Addresses a temporary workflow owner without using a durable run row.
  """

  alias Zaq.Engine.Workflows.EphemeralRun

  defstruct [:reference]

  def create(run) do
    with {:ok, _pid} <-
           DynamicSupervisor.start_child(EphemeralRun.Supervisor, {EphemeralRun, run}) do
      {:ok, run}
    end
  end
end

defimpl Zaq.Engine.Workflows.ExecutionDriver, for: Zaq.Engine.Workflows.EphemeralDriver do
  alias Zaq.Engine.Workflows.EphemeralRun

  def start(driver, _run, opts, launch),
    do: EphemeralRun.call(driver.reference, {:drive, :start, opts, launch})

  def resume(driver, _run, opts, launch),
    do: EphemeralRun.call(driver.reference, {:drive, :resume, opts, launch})

  def pause(driver, _run), do: EphemeralRun.call(driver.reference, :pause)
  def cancel(driver, _run), do: EphemeralRun.call(driver.reference, :cancel)
end
