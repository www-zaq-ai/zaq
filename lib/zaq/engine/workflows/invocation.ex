defmodule Zaq.Engine.Workflows.Invocation do
  @moduledoc """
  Trusted return policy and deadline for one saved-workflow start or resume.

  A deadline uses the local Engine's monotonic clock. It is never persisted
  or sent to another node.
  """

  defstruct return: :run, deadline_ms: nil

  @type t :: %__MODULE__{return: :run | :output, deadline_ms: integer() | nil}

  @max_receive_ms 4_294_967_295

  @spec new(keyword(), :sync | :async, integer()) :: {:ok, t()} | {:error, term()}
  def new(opts, delivery, started_ms \\ System.monotonic_time(:millisecond)) do
    with {:ok, return} <- option(opts, :return, :run),
         :ok <- validate_return(return, delivery),
         {:ok, deadline_ms} <- deadline(Keyword.get_values(opts, :timeout_ms), started_ms) do
      {:ok, %__MODULE__{return: return, deadline_ms: deadline_ms}}
    end
  end

  @spec remaining_ms(t(), integer()) :: non_neg_integer() | :infinity
  def remaining_ms(invocation, now_ms \\ System.monotonic_time(:millisecond))
  def remaining_ms(%__MODULE__{deadline_ms: nil}, _now_ms), do: :infinity

  def remaining_ms(%__MODULE__{deadline_ms: deadline_ms}, now_ms),
    do: max(deadline_ms - now_ms, 0)

  def opt_in?(%__MODULE__{return: :run, deadline_ms: nil}), do: false
  def opt_in?(%__MODULE__{}), do: true

  @doc "Returns a wait within the runtime's receive limit; recheck the budget after it elapses."
  def receive_timeout(%__MODULE__{deadline_ms: nil}), do: :infinity
  def receive_timeout(invocation), do: min(@max_receive_ms, remaining_ms(invocation))

  @doc "Stops the current workflow operation before it can start or accept more work."
  def check_deadline!(%__MODULE__{} = invocation) do
    if remaining_ms(invocation) == 0, do: throw(:execution_deadline_exceeded), else: :ok
  end

  @doc "Caps the Action's local timeout without extending the invocation budget."
  def step_timeout(%__MODULE__{} = invocation, timeout_ms) do
    case remaining_ms(invocation) do
      :infinity -> timeout_ms
      0 -> throw(:execution_deadline_exceeded)
      remaining -> min(timeout_ms || remaining, remaining)
    end
  end

  defp option(opts, key, default) do
    case Keyword.get_values(opts, key) do
      [] -> {:ok, default}
      [value] -> {:ok, value}
      _duplicates -> {:error, {:duplicate_invocation_option, key}}
    end
  end

  defp validate_return(:output, :async), do: {:error, :async_output_not_supported}
  defp validate_return(return, _delivery) when return in [:run, :output], do: :ok
  defp validate_return(return, _delivery), do: {:error, {:invalid_return, return}}

  defp deadline([], _started_ms), do: {:ok, nil}

  defp deadline([timeout_ms], started_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: {:ok, started_ms + timeout_ms}

  defp deadline([timeout_ms], _started_ms), do: {:error, {:invalid_timeout_ms, timeout_ms}}

  defp deadline(_duplicates, _started_ms),
    do: {:error, {:duplicate_invocation_option, :timeout_ms}}
end
