defmodule Zaq.System.Command do
  @moduledoc """
  General-purpose runner for external CLI commands.

  Resolves an executable (a bare name looked up on `PATH`, or an absolute path),
  runs it through MuonTrap with an explicit argument list, captures combined
  stdout and stderr, and enforces an elapsed time limit.

  This is the shared primitive behind CLI-backed features (e.g.
  `Zaq.Agent.Tools.Web.Browsing`). Callers build the argument list and interpret
  the output; this module owns only the process plumbing.

  ## Return values

      {:ok, output}                               # exit status 0
      {:error, %{exit_code: code, output: out}}   # non-zero exit
      {:error, %{exit_code: :enoent, output: _}}  # executable not found
      {:error, %{exit_code: :timeout, output: _}} # exceeded :timeout_ms

  `output` contains combined stdout and stderr with trailing newlines removed.
  """

  use Boundary, top_level?: true

  require Logger

  @default_timeout_ms 60_000

  @type result :: {:ok, String.t()} | {:error, %{exit_code: term(), output: String.t()}}

  @doc """
  The default hard timeout (ms) applied when a caller passes no `:timeout_ms`.

  Exposed so callers that layer their own timeout logic (e.g.
  `Zaq.Agent.Tools.Web.Browsing`) can share this constant instead of duplicating
  the literal, which would silently drift.
  """
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc """
  Runs `executable` with `args` and returns its combined output.

  ## Options

    * `:timeout_ms` — elapsed time limit, regardless of output activity;
      defaults to #{@default_timeout_ms}ms.
    * `:env` — environment overrides for this command only.
    * `:log_label` — label used in error/timeout log lines; defaults to the
      executable's basename. Arguments are **never** logged (they may carry
      secrets/PII) — a caller that wants to log a command must do so itself.
  """
  @spec run(String.t(), [String.t()], keyword()) :: result()
  def run(executable, args \\ [], opts \\ []) when is_binary(executable) and is_list(args) do
    timeout_ms = opts[:timeout_ms] || @default_timeout_ms
    label = opts[:log_label] || Path.basename(executable)

    case System.find_executable(executable) do
      nil ->
        Logger.error("[Command] executable not found: #{executable}")
        {:error, %{exit_code: :enoent, output: "executable not found: #{executable}"}}

      resolved ->
        resolved
        |> invoke(args, Keyword.get(opts, :env, []), timeout_ms)
        |> result(label, timeout_ms)
    end
  end

  defp invoke(_executable, _args, _env, timeout) when is_integer(timeout) and timeout <= 0,
    do: {"", :timeout}

  defp invoke(executable, args, env, timeout) do
    caller = self()
    result_ref = make_ref()
    opts = [env: env, stderr_to_stdout: true, delay_to_sigkill: 100]
    opts = if timeout == :infinity, do: opts, else: Keyword.put(opts, :timeout, timeout)

    {runner, monitor} =
      spawn_monitor(fn ->
        runner = self()
        spawn(fn -> watch_caller(caller, runner, result_ref) end)

        receive do
          ^result_ref -> send(caller, {result_ref, run_trapped(executable, args, opts)})
        end
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^runner, _} ->
        {"command runner failed", :runner_failed}
    end
  end

  defp run_trapped(executable, args, opts) do
    MuonTrap.cmd(executable, args, opts)
  rescue
    error in ErlangError ->
      case error.original do
        :enoent -> {"executable not found: #{executable}", :enoent}
        _ -> {"command runner failed", :runner_failed}
      end
  end

  defp watch_caller(caller, runner, ready) do
    caller_ref = Process.monitor(caller)
    runner_ref = Process.monitor(runner)
    if Process.alive?(caller), do: send(runner, ready)

    receive do
      {:DOWN, ^caller_ref, :process, ^caller, _} -> Process.exit(runner, :kill)
      {:DOWN, ^runner_ref, :process, ^runner, _} -> :ok
    end
  end

  defp result({output, 0}, _label, _timeout), do: {:ok, String.trim_trailing(output, "\n")}

  defp result({output, :timeout}, label, timeout) do
    Logger.error("[Command] #{label} timed out after #{timeout}ms")
    {:error, %{exit_code: :timeout, output: String.trim_trailing(output, "\n")}}
  end

  defp result({output, code}, label, _timeout) do
    Logger.error("[Command] #{label} exited with code #{code}")
    {:error, %{exit_code: code, output: String.trim_trailing(output, "\n")}}
  end
end
