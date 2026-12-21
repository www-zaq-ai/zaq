defmodule Zaq.System.CommandTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag capture_log: true

  alias Zaq.System.Command

  # Writes a temporary executable and returns its absolute path so run/3
  # exercises the real Port path without depending on any installed tool.
  defp fake_bin(body) do
    path = Path.join(System.tmp_dir!(), "zaq_command_fake_#{System.unique_integer([:positive])}")
    File.write!(path, body)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  # Prints each received argument on its own line — lets tests assert exact,
  # unsplit argument passing.
  defp echo_args_bin, do: fake_bin(~s(#!/bin/sh\nfor a in "$@"; do echo "$a"; done\n))

  describe "run/3 success" do
    test "returns trimmed stdout on exit 0" do
      bin = echo_args_bin()

      assert {:ok, output} = Command.run(bin, ["hello", "world"])
      assert output == "hello\nworld"
    end

    test "passes each argument as a separate process arg (no shell interpretation)" do
      bin = echo_args_bin()

      injection = "@e2; rm -rf /"
      assert {:ok, output} = Command.run(bin, ["fill", injection])
      assert injection in String.split(output, "\n")
    end

    test "keeps output whose final line has no trailing newline" do
      # `printf` without a trailing \n arrives as a :noeol-equivalent chunk and
      # must not be dropped when the process exits.
      bin = fake_bin(~s(#!/bin/sh\nprintf 'no-newline-tail'\n))

      assert {:ok, "no-newline-tail"} = Command.run(bin, [])
    end

    @tag timeout: 5_000
    test "accepts an infinite timeout and captures output on successful exit" do
      bin = fake_bin("#!/bin/sh\necho no-deadline\n")

      assert Command.run(bin, [], timeout_ms: :infinity) == {:ok, "no-deadline"}
    end

    test "runs a bare executable name resolved on PATH" do
      # `true` exits 0 with no output; proves PATH resolution (not just abs paths).
      assert {:ok, ""} = Command.run("true", [])
    end
  end

  describe "run/3 failures" do
    test "maps a non-zero exit to an error tuple with the code and output" do
      bin = fake_bin(~s(#!/bin/sh\necho boom\nexit 3\n))

      assert {:error, %{exit_code: 3, output: output}} = Command.run(bin, ["x"])
      assert output =~ "boom"
    end

    test "preserves an unterminated trailing line on a non-zero exit too" do
      bin = fake_bin(~s(#!/bin/sh\nprintf 'partial-error'\nexit 2\n))

      assert {:error, %{exit_code: 2, output: "partial-error"}} = Command.run(bin, [])
    end

    test "returns :enoent when the executable is not found" do
      assert {:error, %{exit_code: :enoent, output: output}} =
               Command.run("/nonexistent/zaq-command-xyz", [])

      assert output =~ "not found"
    end

    test "returns :timeout when the command exceeds the timeout" do
      bin = fake_bin(~s(#!/bin/sh\nsleep 5\n))

      assert {:error, %{exit_code: :timeout}} = Command.run(bin, [], timeout_ms: 50)
    end

    @tag :tmp_dir
    test "does not execute a command when its timeout has already expired", %{tmp_dir: dir} do
      bin = fake_bin("#!/bin/sh\ntouch \"$1\"\n")

      for timeout <- [0, -1] do
        marker = Path.join(dir, "command-ran-#{timeout}")

        assert {:error, %{exit_code: :timeout, output: ""}} =
                 Command.run(bin, [marker], timeout_ms: timeout)

        refute File.exists?(marker)
      end
    end

    test "returns a runner failure when the runner exits before replying" do
      bin = echo_args_bin()
      env = Stream.map([:trigger], fn _ -> exit(:shutdown) end)

      assert {:error, %{exit_code: :runner_failed, output: "command runner failed"}} =
               Command.run(bin, [], env: env)
    end

    test "returns a runner failure when an Erlang error occurs before opening the port" do
      bin = echo_args_bin()
      env = Stream.map([:trigger], fn _ -> :erlang.error(:eacces) end)

      assert {:error, %{exit_code: :runner_failed, output: "command runner failed"}} =
               Command.run(bin, [], env: env)
    end

    property "output cadence cannot extend a command deadline" do
      bin =
        fake_bin("""
        #!/bin/sh
        printf 'started\\n'
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          printf 'chunk\\n'
          sleep "$1"
        done
        """)

      check all(interval_ms <- integer(40..75), max_runs: 5) do
        assert {:error, %{exit_code: :timeout, output: output}} =
                 Command.run(bin, [Float.to_string(interval_ms / 1_000)], timeout_ms: 500)

        assert String.starts_with?(output, "started\nchunk")
      end
    end

    @tag timeout: 5_000
    test "expires even when output is continuously available" do
      producer = """
      printf 'started\\n'
      end=$(($(date +%s) + 2))
      while [ "$(date +%s)" -lt "$end" ]; do
        printf '%s\\n' chunk chunk chunk chunk chunk chunk chunk chunk || exit 1
      done
      """

      assert {:error, %{exit_code: :timeout, output: output}} =
               Command.run("/bin/sh", ["-c", producer], timeout_ms: 500)

      assert String.starts_with?(output, "started\nchunk")
    end

    test "terminates the CLI after a timeout even when it ignores TERM" do
      bin = fake_bin("#!/bin/sh\ntrap '' TERM\nprintf '%s\\n' \"$$\"\nwhile :; do :; done\n")

      assert {:error, %{exit_code: :timeout, output: pid}} =
               Command.run(bin, [], timeout_ms: 500)

      assert pid =~ ~r/^\d+$/
      assert_process_stopped(pid)
    end
  end

  @tag :tmp_dir
  test "terminates the CLI when its command caller dies", %{tmp_dir: dir} do
    pid_file = Path.join(dir, "command-pid")

    bin =
      fake_bin(~S"""
      #!/bin/sh
      trap '' TERM
      echo "$$" > "$1"
      while :; do :; done
      """)

    {caller, ref} = spawn_monitor(fn -> Command.run(bin, [pid_file], timeout_ms: :infinity) end)
    assert_eventually(fn -> match?({:ok, <<_, _::binary>>}, File.read(pid_file)) end)
    pid = pid_file |> File.read!() |> String.trim()
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    assert_process_stopped(pid)
  end

  test "supports per-command environment and an infinite deadline" do
    assert {:ok, "override"} =
             Command.run("/bin/sh", ["-c", "printf '%s' \"$ZAQ_COMMAND_TEST\""],
               env: [{"ZAQ_COMMAND_TEST", "override"}],
               timeout_ms: :infinity
             )

    refute System.get_env("ZAQ_COMMAND_TEST") == "override"
  end

  defp assert_process_stopped(pid) do
    assert_eventually(fn ->
      {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
      status != 0
    end)
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end

  describe "captured combined output" do
    test "stderr is merged into stdout" do
      bin = fake_bin(~s(#!/bin/sh\necho out\necho err 1>&2\n))

      assert {:ok, output} = Command.run(bin, [])
      assert output =~ "out"
      assert output =~ "err"
    end
  end
end
