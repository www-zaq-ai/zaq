defmodule Zaq.Agent.Tools.Web.BrowsingTest do
  # async: false — mutates global env vars (AGENT_BROWSER_BIN,
  # AGENT_BROWSER_ALLOWED_DOMAINS, AGENT_BROWSER_TIMEOUT_MS); parallel tests
  # would collide on them.
  use Zaq.DataCase, async: false

  @moduletag capture_log: true

  alias Jido.Action.Schema
  alias Zaq.Agent.Tools.Web.Browsing
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events
  alias Zaq.System.Command

  setup do
    assert {:ok, _} = Zaq.System.save_web_browsing_config(%{})
    prev_bin = System.get_env("AGENT_BROWSER_BIN")
    prev_domains = System.get_env("AGENT_BROWSER_ALLOWED_DOMAINS")
    prev_timeout = System.get_env("AGENT_BROWSER_TIMEOUT_MS")

    on_exit(fn ->
      restore("AGENT_BROWSER_BIN", prev_bin)
      restore("AGENT_BROWSER_ALLOWED_DOMAINS", prev_domains)
      restore("AGENT_BROWSER_TIMEOUT_MS", prev_timeout)
    end)

    :ok
  end

  defp restore(var, nil), do: System.delete_env(var)
  defp restore(var, value), do: System.put_env(var, value)

  defp fake_bin(body) do
    path =
      Path.join(System.tmp_dir!(), "agent_browser_fake_#{System.unique_integer([:positive])}")

    File.write!(path, body)
    File.chmod!(path, 0o755)
    on_exit(fn -> File.rm_rf(path) end)
    System.put_env("AGENT_BROWSER_BIN", path)
    path
  end

  # Echoes each received argument on its own line so tests can assert the exact
  # argv the CLI was invoked with, end-to-end through the Port.
  defp echo_args_bin, do: fake_bin(~s(#!/bin/sh\nfor a in "$@"; do echo "$a"; done\n))

  defp argv({:ok, %{output: output}}), do: String.split(output, "\n", trim: true)

  defp run_browser(params, context) do
    with_holder(context, &Browsing.run(params, &1))
  end

  defp with_holder(context, fun) do
    run_id = context[:run_id] || context["run_id"] || "test-#{System.unique_integer([:positive])}"
    request_id = Ecto.UUID.generate()
    context = Map.merge(context, %{request_id: request_id, resource_owners: [self()]})

    context =
      if Map.has_key?(context, "run_id"), do: context, else: Map.put_new(context, :run_id, run_id)

    try do
      fun.(context)
    after
      NodeRouter.dispatch(Events.finish({:jido_request, request_id}))
    end
  end

  @tag :tmp_dir
  test "retains a timed-out launch for cleanup before allowing the session name to reopen", %{
    tmp_dir: tmp_dir
  } do
    log = Path.join(tmp_dir, "closed")

    fake_bin("""
    #!/bin/sh
    for name in "$@"; do :; done
    case "$1" in
      open)
        echo "$$" > "$AGENT_BROWSER_SOCKET_DIR/$name.pid"
        sleep 2
        ;;
      close)
        echo "$AGENT_BROWSER_SOCKET_DIR" > "#{log}"
        rm -f "$AGENT_BROWSER_SOCKET_DIR/$name.pid"
        ;;
      snapshot) echo "$AGENT_BROWSER_SOCKET_DIR" ;;
    esac
    """)

    name = "timeout-#{System.unique_integer([:positive])}"
    context = %{request_id: name, run_id: name, resource_owners: [self()]}

    assert {:error, "open timed out"} = Browsing.run(%{command: "open", timeout_ms: 500}, context)

    assert {:ok, %{output: dir}} = retry_browser_use(context, 100)
    assert File.dir?(dir)
    closed = log |> File.read!() |> String.trim()
    refute dir == closed
    refute File.exists?(closed)
    assert [] == Path.wildcard("/tmp/zaq-ab-*/#{name}.pid")
    assert %{response: :ok} = NodeRouter.dispatch(Events.finish({:jido_request, name}))
  end

  @tag :tmp_dir
  test "a timed-out frontend cannot start a new daemon after cleanup", %{tmp_dir: tmp_dir} do
    log = Path.join(tmp_dir, "late-start")

    fake_bin("""
    #!/bin/sh
    if [ "$1" = open ]; then
      sleep 0.3
      touch "#{log}"
    fi
    """)

    assert {:error, "open timed out"} = run_browser(%{command: "open", timeout_ms: 100}, %{})
    Process.sleep(350)
    refute File.exists?(log)
  end

  @tag :tmp_dir
  test "a completed request cannot launch a browser", %{tmp_dir: tmp_dir} do
    log = Path.join(tmp_dir, "launched")
    fake_bin("#!/bin/sh\ntouch '#{log}'\n")
    request_id = Ecto.UUID.generate()
    assert %{response: :ok} = NodeRouter.dispatch(Events.finish({:jido_request, request_id}))

    assert {:error, :holder_closed} =
             Browsing.run(%{command: "open"}, %{request_id: request_id, resource_owners: [self()]})

    refute File.exists?(log)
  end

  @tag :tmp_dir
  test "an overlong socket path is rejected before creating a directory or launching", %{
    tmp_dir: tmp_dir
  } do
    root = Path.join(tmp_dir, String.duplicate("x", 104))
    previous_root = System.get_env("AGENT_BROWSER_SOCKET_DIR")
    System.put_env("AGENT_BROWSER_SOCKET_DIR", root)
    on_exit(fn -> restore("AGENT_BROWSER_SOCKET_DIR", previous_root) end)
    launched = Path.join(tmp_dir, "launched")
    fake_bin("#!/bin/sh\ntouch '#{launched}'\n")

    assert {:error,
            "Browser socket path is too long; use a shorter socket directory or session name"} =
             run_browser(%{command: "open"}, %{})

    refute File.exists?(root)
    refute File.exists?(launched)
  end

  @tag :tmp_dir
  test "cleanup waits for an admitted launch and closes its exact private session", %{
    tmp_dir: tmp_dir
  } do
    started = Path.join(tmp_dir, "started")
    permit = Path.join(tmp_dir, "permit")

    fake_bin("""
    #!/bin/sh
    for name in "$@"; do :; done
    case "$1" in
      open)
        echo "$$" > "$AGENT_BROWSER_SOCKET_DIR/$name.pid"
        echo "$AGENT_BROWSER_SOCKET_DIR" > "#{started}"
        while [ ! -f "#{permit}" ]; do sleep 0.02; done
        ;;
      close)
        rm -f "$AGENT_BROWSER_SOCKET_DIR/$name.pid"
        ;;
    esac
    """)

    request_id = Ecto.UUID.generate()
    context = %{request_id: request_id, resource_owners: [self()]}
    launch = Task.async(fn -> Browsing.run(%{command: "open", timeout_ms: 5_000}, context) end)
    assert_eventually(fn -> File.exists?(started) end)
    socket_dir = started |> File.read!() |> String.trim()
    assert %{response: :ok} = NodeRouter.dispatch(Events.finish({:jido_request, request_id}))

    assert {:error, :holder_closed} = Browsing.run(%{command: "open"}, context)
    assert File.dir?(socket_dir)
    File.touch!(permit)
    assert {:ok, _} = Task.await(launch, 1_500)
    assert_eventually(fn -> not File.exists?(socket_dir) end)
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    unless fun.() do
      Process.sleep(20)
      assert_eventually(fun, attempts - 1)
    end
  end

  test "requests can reuse a logical name independently and close without a policy lookup" do
    fake_bin("#!/bin/sh\necho \"$AGENT_BROWSER_SOCKET_DIR\"\n")
    name = "exclusive-#{System.unique_integer([:positive])}"
    other = Ecto.UUID.generate()
    context = %{request_id: name, run_id: name, resource_owners: [self()]}

    assert {:ok, %{output: first}} = Browsing.run(%{command: "snapshot"}, context)

    assert {:ok, %{output: other_session}} =
             Browsing.run(%{command: "snapshot"}, %{context | request_id: other})

    refute first == other_session

    assert {:ok, %{output: ^first}} =
             Browsing.run(%{command: "close"}, Map.put(context, :node_router, :unavailable))

    refute File.exists?(first)
    assert File.exists?(other_session)
    assert {:ok, %{output: second}} = Browsing.run(%{command: "snapshot"}, context)
    refute first == second
    assert %{response: :ok} = NodeRouter.dispatch(Events.finish({:jido_request, name}))
    assert %{response: :ok} = NodeRouter.dispatch(Events.finish({:jido_request, other}))
  end

  defp retry_browser_use(context, attempts) do
    case Browsing.run(%{command: "snapshot"}, context) do
      {:error, :resource_closing} when attempts > 0 ->
        Process.sleep(10)
        retry_browser_use(context, attempts - 1)

      other ->
        other
    end
  end

  defp stub_screenshot_destination do
    {:ok, folder} = Provenance.seal(%Record{id: "folder-1", kind: :folder, name: "example.org"})

    Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
      case event.opts[:action] do
        :system_config_get_web_browsing_config ->
          %{
            event
            | response:
                {:ok,
                 %Zaq.System.WebBrowsingConfig{
                   provider: "google_drive",
                   config_id: 12,
                   folder_id: "parent-17"
                 }}
          }

        :data_source_list_files ->
          %{event | response: {:ok, %{records: [folder]}}}

        other ->
          flunk("unexpected action #{inspect(other)}")
      end
    end)

    %{node_router: Zaq.NodeRouterMock}
  end

  describe "schema/0 and output_schema/0" do
    test "declares Zoi schemas and excludes model-controlled policy and screenshot path" do
      assert Schema.schema_type(Browsing.schema()) == :zoi
      assert Schema.schema_type(Browsing.output_schema()) == :zoi
      assert :ok = Schema.validate_config_schema(Browsing.schema())
      assert :ok = Schema.validate_config_schema(Browsing.output_schema())

      input = Schema.to_json_schema(Browsing.schema())
      assert "screenshot" in get_in(input, [:properties, :command, :enum])
      refute Map.has_key?(input.properties, :allowed_domains)
      refute Map.has_key?(input.properties, :path)

      output = Schema.to_json_schema(Browsing.output_schema())
      assert Map.has_key?(output.properties, :record)
      refute Map.has_key?(output.properties, :document_id)
    end

    test "validates command-specific inputs, positive timeout, and Record output" do
      assert {:error, _} = Zoi.parse(Browsing.schema(), %{command: "eval"})
      assert {:error, _} = Zoi.parse(Browsing.schema(), %{command: "fill", selector: "@e1"})
      assert {:error, _} = Zoi.parse(Browsing.schema(), %{command: "snapshot", timeout_ms: 0})

      assert {:ok, %{command: "snapshot", timeout_ms: 1234}} =
               Zoi.parse(Browsing.schema(), %{command: "snapshot", timeout_ms: 1234})

      assert {:ok, _} = Zoi.parse(Browsing.schema(), %{command: "open"})

      assert {:error, _} =
               Zoi.parse(Browsing.output_schema(), %{
                 command: "screenshot",
                 output: "Screenshot saved"
               })

      assert {:error, _} =
               Zoi.parse(Browsing.output_schema(), %{
                 command: "screenshot",
                 output: "Screenshot saved",
                 record: %Record{id: "unsigned", kind: :file}
               })

      assert {:ok, _} =
               Zoi.parse(Browsing.output_schema(), %{command: "snapshot", output: "page"})

      {:ok, record} = Provenance.seal(%Record{id: "capture-1", kind: :file})

      assert {:ok, %{record: %Record{id: "capture-1"}}} =
               Zoi.parse(Browsing.output_schema(), %{
                 command: "screenshot",
                 output: "Screenshot saved",
                 record: record |> Jason.encode!() |> Jason.decode!()
               })

      assert {:error, _} =
               Zoi.parse(Browsing.output_schema(), %{
                 command: "screenshot",
                 output: "Screenshot saved",
                 record: %{record | id: "tampered"}
               })
    end

    test "validated execution rejects unknown or malformed input before spawning" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      for params <- [
            %{command: "eval"},
            %{command: "fill", selector: "@e1"},
            %{command: "snapshot", timeout_ms: -1},
            %{command: "snapshot", allowed_domains: "attacker.test"},
            %{command: "screenshot", path: "/tmp/attacker.png"}
          ] do
        assert {:error, _} = Jido.Exec.run(Browsing, params, %{})
      end
    end

    test "declares a react per-tool timeout above its per-command self-timeout" do
      # Per-command self-timeout (shared default) + 30s headroom. Derived from
      # Command.default_timeout_ms/0 so this doesn't break if that default moves.
      assert Browsing.tool_timeout_ms() == Command.default_timeout_ms() + 30_000
    end
  end

  describe "run/2 argument building" do
    setup do
      echo_args_bin()
      :ok
    end

    test "open passes the url and a session derived from the run id" do
      args = argv(run_browser(%{command: "open", url: "https://acme.test"}, %{run_id: "r1"}))

      # subcommand + positional url come first, in order (agent-browser expects
      # `subcommand [args...] [flags...]`), then the session flag.
      assert Enum.take(args, 2) == ["open", "https://acme.test"]
      assert "--session" in args
      assert "r1" in args
    end

    test "open without a url still launches" do
      args = argv(run_browser(%{command: "open"}, %{}))
      assert "open" in args
      refute Enum.any?(args, &String.starts_with?(&1, "http"))
    end

    test "snapshot requests the ref-annotated tree in a tracked session" do
      args = argv(run_browser(%{command: "snapshot"}, %{run_id: "snapshot-request"}))
      assert Enum.take(args, 2) == ["snapshot", "-i"]
      assert "snapshot-request" in args
    end

    test "a session name or run ID cannot substitute for a trusted holder" do
      assert {:error, :holder_required} =
               Browsing.run(%{command: "snapshot", session: "untracked"}, %{run_id: "request"})
    end

    test "fill passes selector and text as separate args" do
      args =
        argv(
          run_browser(%{command: "fill", selector: "@e2", text: "me@acme.test"}, %{run_id: "r"})
        )

      assert Enum.take(args, 3) == ["fill", "@e2", "me@acme.test"]
    end

    test "press passes the key (form submit via Enter)" do
      args = argv(run_browser(%{command: "press", key: "Enter"}, %{}))
      assert Enum.take(args, 2) == ["press", "Enter"]
    end

    test "select passes selector and value" do
      args = argv(run_browser(%{command: "select", selector: "#country", value: "FR"}, %{}))
      assert ["select", "#country", "FR" | _] = args
    end

    test "an explicit session param overrides the context id" do
      args = argv(run_browser(%{command: "snapshot", session: "custom"}, %{run_id: "r1"}))
      assert "custom" in args
      refute "r1" in args
    end

    test "model-supplied domains cannot override administrator policy" do
      assert {:ok, _} =
               Zaq.System.save_web_browsing_config(%{allowed_domains: "acme.test"})

      args =
        argv(
          run_browser(
            %{command: "open", url: "https://acme.test", allowed_domains: "attacker.test"},
            %{}
          )
        )

      assert "--allowed-domains" in args
      assert "acme.test" in args
      refute "attacker.test" in args
    end

    test "administrator policy takes precedence over the legacy environment variable" do
      System.put_env("AGENT_BROWSER_ALLOWED_DOMAINS", "env.test")
      assert {:ok, _} = Zaq.System.save_web_browsing_config(%{allowed_domains: "admin.test"})
      args = argv(run_browser(%{command: "snapshot"}, %{}))
      assert "--allowed-domains" in args
      assert "admin.test" in args
      refute "env.test" in args
    end

    test "blank policy explicitly overrides inherited domain restriction" do
      System.put_env("AGENT_BROWSER_ALLOWED_DOMAINS", "env.test")
      args = argv(run_browser(%{command: "snapshot"}, %{}))
      assert "--allowed-domains" in args
      refute "env.test" in args
    end

    test "blank policy is passed as an actual empty argv value" do
      fake_bin(~s(#!/bin/sh\nfor a in "$@"; do printf '[%s]\\n' "$a"; done\n))
      System.put_env("AGENT_BROWSER_ALLOWED_DOMAINS", "env.test")

      assert {:ok, %{output: output}} = run_browser(%{command: "snapshot"}, %{})
      assert output =~ "[--allowed-domains]\n[]"
    end

    test "wait passes a selector-or-milliseconds value" do
      args = argv(run_browser(%{command: "wait", wait_for: "3000"}, %{}))
      assert ["wait", "3000" | _] = args
    end

    test "text maps to the CLI `get text <selector>`" do
      args = argv(run_browser(%{command: "text", selector: "body"}, %{}))
      assert ["get", "text", "body" | _] = args
    end

    test "uncheck passes the selector" do
      args = argv(run_browser(%{command: "uncheck", selector: "#agree"}, %{}))
      assert ["uncheck", "#agree" | _] = args
    end

    test "url maps to the CLI `get url` (for verifying navigation)" do
      args = argv(run_browser(%{command: "url"}, %{}))
      assert ["get", "url" | _] = args
    end

    test "scrollintoview passes the selector" do
      args = argv(run_browser(%{command: "scrollintoview", selector: "@e5"}, %{}))
      assert ["scrollintoview", "@e5" | _] = args
    end

    test "type passes selector and text" do
      args =
        argv(run_browser(%{command: "type", selector: "@e3", text: "hello world"}, %{}))

      assert ["type", "@e3", "hello world" | _] = args
    end

    test "check passes the selector" do
      args = argv(run_browser(%{command: "check", selector: "#agree"}, %{}))
      assert ["check", "#agree" | _] = args
    end

    @tag :tmp_dir
    test "closing an absent session does not create a directory or invoke the CLI", %{
      tmp_dir: tmp_dir
    } do
      root = Path.join(tmp_dir, "sockets")
      previous_root = System.get_env("AGENT_BROWSER_SOCKET_DIR")
      System.put_env("AGENT_BROWSER_SOCKET_DIR", root)
      on_exit(fn -> restore("AGENT_BROWSER_SOCKET_DIR", previous_root) end)
      launched = Path.join(tmp_dir, "launched")
      fake_bin("#!/bin/sh\ntouch '#{launched}'\n")

      assert {:ok, %{command: "close", output: ""}} = run_browser(%{command: "close"}, %{})
      refute File.exists?(root)
      refute File.exists?(launched)
    end

    test "an integer run id is stringified into the session" do
      args = argv(run_browser(%{command: "snapshot"}, %{run_id: 42}))
      assert "42" in args
    end

    test "a string-keyed run id in the context is honored" do
      args = argv(run_browser(%{command: "snapshot"}, %{"run_id" => "str-key"}))
      assert "str-key" in args
    end

    test "form-value text with shell metacharacters is passed intact" do
      injection = "a'; drop table; --"
      args = argv(run_browser(%{command: "fill", selector: "@e2", text: injection}, %{}))
      assert injection in args
    end
  end

  describe "run/2 validation" do
    test "folder and file child Actions share the inherited trace route with distinct identities" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/'
elif [ "$1" = "screenshot" ]; then
  printf '\211PNG\r\n\032\nDATA' > "$2"
fi
))
      {:ok, folder} = Provenance.seal(%Record{id: "trace-folder", kind: :folder})
      {:ok, document} = Provenance.seal(%Record{id: "trace-document", kind: :file})
      owner = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn event ->
        response =
          case event.opts[:action] do
            :system_config_get_web_browsing_config ->
              {:ok,
               %Zaq.System.WebBrowsingConfig{
                 provider: "google_drive",
                 config_id: 12,
                 folder_id: "parent"
               }}

            :data_source_list_files ->
              {:ok, %{records: []}}

            :data_source_create_file ->
              {:ok,
               %{record: if(event.request.params["kind"] == "folder", do: folder, else: document)}}
          end

        %{event | response: response}
      end)

      context = %{
        node_router: Zaq.NodeRouterMock,
        tool_call_id: "browser-root",
        on_tool_event: fn event ->
          send(owner, {:browser_trace, event})
          :ok
        end
      }

      assert {:ok, %{record: ^document}} = run_browser(%{command: "screenshot"}, context)
      assert_receive {:browser_trace, folder_started}
      assert_receive {:browser_trace, folder_done}
      assert_receive {:browser_trace, file_started}
      assert_receive {:browser_trace, file_done}
      assert folder_started.tool_call_id != file_started.tool_call_id

      assert Enum.all?(
               [folder_started, folder_done, file_started, file_done],
               &(&1.data.parent_id == "browser-root")
             )

      assert folder_done.data.outcome == "succeeded"
      assert file_done.data.outcome == "succeeded"
    end

    test "captures the current redirected page to its hostname folder and never returns bytes or local path" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  printf 'https://final.example.org/Reports/Q3?secret=yes\n'
elif [ "$1" = "screenshot" ]; then
  printf '\211PNG\r\n\032\nDATA' > "$2"
  echo "screenshot saved $2"
fi
))

      {:ok, folder} =
        Provenance.seal(%Record{
          id: "canonical-folder-99",
          kind: :folder,
          name: "final.example.org"
        })

      {:ok, document} = Provenance.seal(%Record{id: "saved-100", kind: :file})
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17",
                     allowed_domains: ""
                   }}
            }

          :data_source_list_files ->
            %{event | response: {:ok, %{records: [folder]}}}

          :data_source_create_file ->
            params = event.request.params
            send(test_pid, {:screenshot_upload, params, event.actor})
            %{event | response: {:ok, %{record: document}}}

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:ok, %{record: %Record{id: "saved-100"} = saved, output: "Screenshot saved"}} =
               with_holder(%{node_router: Zaq.NodeRouterMock}, fn context ->
                 Jido.Exec.run(Browsing, %{command: "screenshot"}, context)
               end)

      assert saved.provenance_ref == document.provenance_ref

      assert_received {:screenshot_upload,
                       %{
                         "parent_id" => "canonical-folder-99",
                         "config_id" => "12",
                         "content" => content,
                         "name" => name,
                         "mime_type" => "image/png"
                       }, _actor}

      assert content == <<137, 80, 78, 71, 13, 10, 26, 10, 68, 65, 84, 65>>
      assert name =~ ~r/^reports-q3--\d{8}T\d{9}Z--[a-f0-9]{24}\.png$/
      refute name =~ "secret"

      assert {:ok, %{record: %Record{id: "saved-100"}}} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert_received {:screenshot_upload, %{"name" => second_name}, _actor}
      refute second_name == name
      refute Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) |> Enum.any?()
    end

    test "screenshot without destination never invokes the CLI" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, "Screenshot destination is not configured"} =
               run_browser(%{command: "screenshot"}, %{})
    end

    test "rejects a non-web current page without creating a folder or screenshot" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'about:blank'; else exit 14; fi
))

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        assert event.opts[:action] == :system_config_get_web_browsing_config

        %{
          event
          | response:
              {:ok,
               %Zaq.System.WebBrowsingConfig{
                 provider: "disk",
                 config_id: 2,
                 folder_path: "volume-a/Captures"
               }}
        }
      end)

      assert {:error, "Screenshot requires a current HTTP(S) page"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})
    end

    test "rejects an HTTP scheme without a host without listing or capturing" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https:relative'; else exit 14; fi
))
      before = Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png"))

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        assert event.opts[:action] == :system_config_get_web_browsing_config

        %{
          event
          | response:
              {:ok,
               %Zaq.System.WebBrowsingConfig{
                 provider: "disk",
                 config_id: 2,
                 folder_path: "volume-a/Captures"
               }}
        }
      end)

      assert {:error, "Screenshot requires a current HTTP(S) page"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == before
    end

    test "fails closed when the destination folder cannot be listed" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https://example.org/'; else exit 14; fi
))
      before = Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png"))

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "disk",
                     config_id: 2,
                     folder_path: "volume-a/Captures"
                   }}
            }

          :data_source_list_files ->
            assert event.request.provider == "disk"
            assert event.request.params["config_id"] == 2
            assert event.request.params["filters"]["parent"] == "volume-a/Captures"
            %{event | response: {:error, :unavailable}}

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:error, "Screenshot destination folder could not be listed"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == before
    end

    test "recovers a concurrent folder creation from the canonical second listing" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/'
elif [ "$1" = "screenshot" ]; then
  printf '\211PNG\r\n\032\nDATA' > "$2"
else
  exit 14
fi
))

      {:ok, raced_folder} =
        Provenance.seal(%Record{id: "race-folder-42", kind: :folder, name: "example.org"})

      {:ok, saved_record} = Provenance.seal(%Record{id: "saved-race-43", kind: :file})
      counter = start_supervised!({Agent, fn -> 0 end})
      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17"
                   }}
            }

          :data_source_list_files ->
            params = event.request.params
            assert event.request.provider == "google_drive"
            assert params["config_id"] == 12
            assert params["filters"]["parent"] == "parent-17"

            case Agent.get_and_update(counter, fn n -> {n, n + 1} end) do
              0 ->
                send(test_pid, :race_initial_listing)
                %{event | response: {:ok, %{records: []}}}

              1 ->
                send(test_pid, :race_relisting)
                %{event | response: {:ok, %{records: [raced_folder]}}}

              n ->
                flunk("unexpected listing number #{n + 1}")
            end

          :data_source_create_file ->
            params = event.request.params

            case params["kind"] do
              "folder" ->
                send(test_pid, {:race_folder_create, params})
                assert params["parent_id"] == "parent-17"
                assert params["name"] == "example.org"
                %{event | response: {:error, :already_exists}}

              nil ->
                send(test_pid, {:race_upload, params})
                %{event | response: {:ok, %{record: saved_record}}}

              kind ->
                flunk("unexpected create kind #{inspect(kind)}")
            end

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      before = Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png"))

      assert {:ok, %{record: %Record{id: "saved-race-43"}, output: "Screenshot saved"} = result} =
               with_holder(%{node_router: Zaq.NodeRouterMock}, fn context ->
                 Jido.Exec.run(Browsing, %{command: "screenshot"}, context)
               end)

      assert result == %{command: "screenshot", record: saved_record, output: "Screenshot saved"}
      assert_received :race_initial_listing
      assert_received {:race_folder_create, %{"kind" => "folder"}}
      assert_received :race_relisting

      assert_received {:race_upload,
                       %{
                         "parent_id" => "race-folder-42",
                         "content" => content,
                         "name" => name,
                         "mime_type" => "image/png"
                       }}

      assert content == <<137, 80, 78, 71, 13, 10, 26, 10, 68, 65, 84, 65>>
      assert name =~ ~r/^home--\d{8}T\d{9}Z--[a-f0-9]{24}\.png$/
      response = Jason.encode!(result)
      refute response =~ Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10, 68, 65, 84, 65>>)
      refute response =~ <<137, 80, 78, 71, 13, 10, 26, 10, 68, 65, 84, 65>>
      refute response =~ System.tmp_dir!()
      refute_received :race_initial_listing
      refute_received :race_relisting
      refute_received {:race_folder_create, _}
      refute_received {:race_upload, _}
      assert Agent.get(counter, & &1) == 2
      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == before
    end

    test "does not accept a same-name file as the concurrently created folder" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https://example.org/'; else exit 14; fi
))

      {:ok, same_name_file} =
        Provenance.seal(%Record{id: "not-a-folder", kind: :file, name: "example.org"})

      counter = start_supervised!({Agent, fn -> 0 end})
      before = Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png"))

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17"
                   }}
            }

          :data_source_list_files ->
            assert event.request.provider == "google_drive"
            assert event.request.params["config_id"] == 12
            assert event.request.params["filters"]["parent"] == "parent-17"

            case Agent.get_and_update(counter, fn n -> {n, n + 1} end) do
              0 -> %{event | response: {:ok, %{records: []}}}
              1 -> %{event | response: {:ok, %{records: [same_name_file]}}}
              n -> flunk("unexpected listing number #{n + 1}")
            end

          :data_source_create_file ->
            assert event.request.params["kind"] == "folder"
            assert event.request.provider == "google_drive"
            assert event.request.params["config_id"] == "12"
            assert event.request.params["parent_id"] == "parent-17"
            assert event.request.params["name"] == "example.org"
            %{event | response: {:error, :already_exists}}

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:error, "Screenshot destination folder could not be created"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert Agent.get(counter, & &1) == 2
      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == before
    end

    test "missing PNG fails without reporting storage success and cleans its owned file" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https://example.org/'; else echo 'ok'; fi
))

      {:ok, folder} = Provenance.seal(%Record{id: "folder-1", kind: :folder, name: "example.org"})

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17"
                   }}
            }

          :data_source_list_files ->
            %{event | response: {:ok, %{records: [folder]}}}

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:error, "Screenshot file missing, too large or not a valid PNG"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == []
    end

    test "oversized PNG is rejected before upload and its temporary file is removed" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/'
elif [ "$1" = "screenshot" ]; then
  printf '\211PNG\r\n\032\n' > "$2"
  dd if=/dev/zero bs=1048576 count=11 >> "$2" 2>/dev/null
fi
))

      {:ok, folder} = Provenance.seal(%Record{id: "folder-1", kind: :folder, name: "example.org"})

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17"
                   }}
            }

          :data_source_list_files ->
            %{event | response: {:ok, %{records: [folder]}}}

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:error, "Screenshot file missing, too large or not a valid PNG"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == []
    end

    test "incomplete folder listing stops capture rather than creating a duplicate" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https://example.org/'; else exit 37; fi
))

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "parent-17"
                   }}
            }

          :data_source_list_files ->
            %{
              event
              | response: {:ok, %{records: [], pagination: %{has_more?: true, cursor: "next"}}}
            }

          other ->
            flunk("unexpected action #{inspect(other)}")
        end
      end)

      assert {:error, "Screenshot destination folder listing is incomplete"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})
    end

    test "creates a hostname folder, uses its canonical ID and does not claim success on upload failure" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/'
elif [ "$1" = "screenshot" ]; then
  printf '\211PNG\r\n\032\nDATA' > "$2"
fi
))

      {:ok, folder} =
        Provenance.seal(%Record{id: "created-folder-77", kind: :folder, name: "example.org"})

      test_pid = self()

      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        case event.opts[:action] do
          :system_config_get_web_browsing_config ->
            %{
              event
              | response:
                  {:ok,
                   %Zaq.System.WebBrowsingConfig{
                     provider: "google_drive",
                     config_id: 12,
                     folder_id: "root-folder"
                   }}
            }

          :data_source_list_files ->
            %{event | response: {:ok, %{records: []}}}

          :data_source_create_file ->
            params = event.request.params
            send(test_pid, {:screenshot_create, params})

            response =
              if params["kind"] == "folder",
                do: {:ok, %{record: folder}},
                else: {:error, :permission_denied}

            %{event | response: response}
        end
      end)

      assert {:error, "Screenshot could not be saved to the configured destination"} =
               run_browser(%{command: "screenshot"}, %{node_router: Zaq.NodeRouterMock})

      assert_received {:screenshot_create,
                       %{
                         "parent_id" => "root-folder",
                         "name" => "example.org",
                         "kind" => "folder"
                       }}

      assert_received {:screenshot_create, %{"parent_id" => "created-folder-77", "name" => name}}
      assert name =~ ~r/^home--.*\.png$/
      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == []
    end

    test "fails closed when the Engine cannot supply an administrator policy" do
      Mox.stub(Zaq.NodeRouterMock, :dispatch, fn %Zaq.Event{} = event ->
        %Zaq.Event{event | response: {:error, :unavailable}}
      end)

      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, "Web browsing policy unavailable; browser command not executed"} =
               run_browser(%{command: "snapshot"}, %{node_router: Zaq.NodeRouterMock})
    end

    test "rejects a command outside the allowlist without spawning" do
      # No fake bin set — a spawn would fail with :enoent; validation must short-circuit.
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, message} = Browsing.run(%{command: "eval"}, %{})
      assert message =~ "unsupported command: eval"
      assert message =~ "Allowed:"
    end

    test "reports a missing required argument" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, "fill requires: text"} =
               Browsing.run(%{command: "fill", selector: "@e2"}, %{})

      assert {:error, "click requires: selector"} = Browsing.run(%{command: "click"}, %{})
    end

    test "reports each missing required argument per command" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, "type requires: text"} =
               Browsing.run(%{command: "type", selector: "@e2"}, %{})

      assert {:error, "select requires: value"} =
               Browsing.run(%{command: "select", selector: "#c"}, %{})

      assert {:error, "press requires: key"} = Browsing.run(%{command: "press"}, %{})
      assert {:error, "check requires: selector"} = Browsing.run(%{command: "check"}, %{})
      assert {:error, "wait requires: wait_for"} = Browsing.run(%{command: "wait"}, %{})
      assert {:error, "text requires: selector"} = Browsing.run(%{command: "text"}, %{})

      assert {:error, "scrollintoview requires: selector"} =
               Browsing.run(%{command: "scrollintoview"}, %{})
    end

    test "a blank string argument is treated as missing" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/should-not-run")

      assert {:error, "click requires: selector"} =
               Browsing.run(%{command: "click", selector: "   "}, %{})
    end
  end

  describe "run/2 error mapping" do
    test "maps a binary removed after reading the page URL to the screenshot install hint" do
      path = fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/'
  rm -f "$0"
else
  exit 14
fi
))
      before = Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png"))

      assert {:error, "Screenshot capture failed: agent-browser not installed"} =
               run_browser(%{command: "screenshot"}, stub_screenshot_destination())

      refute File.exists?(path)
      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == before
    end

    test "screenshot CLI failure retains bounded diagnostics without leaking local path or page URL" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then
  echo 'https://example.org/page?secret=do-not-log'
else
  echo "Capture denied at $2 for https://example.org/private?token=do-not-log" >&2
  exit 42
fi
))

      assert {:error, message} =
               run_browser(%{command: "screenshot"}, stub_screenshot_destination())

      assert message =~ "Screenshot capture failed (exit 42)"
      assert message =~ "Capture denied"
      refute message =~ "do-not-log"
      refute message =~ "example.org"
      refute message =~ System.tmp_dir!()
      assert String.length(message) <= 400
      assert Path.wildcard(Path.join(System.tmp_dir!(), "zaq-browser-*.png")) == []
    end

    test "screenshot timeout is distinguished from a CLI failure" do
      fake_bin(~S(#!/bin/sh
if [ "$1" = "get" ]; then echo 'https://example.org/'; else sleep 5; fi
))

      assert {:error, "Screenshot capture timed out"} =
               run_browser(
                 %{command: "screenshot", timeout_ms: 800},
                 stub_screenshot_destination()
               )
    end

    test "a timeout reading the screenshot URL releases the existing session" do
      fake_bin("""
      #!/bin/sh
      case "$1" in
        get) sleep 5 ;;
        snapshot) echo "$AGENT_BROWSER_SOCKET_DIR" ;;
      esac
      """)

      with_holder(stub_screenshot_destination(), fn context ->
        assert {:ok, %{output: first}} = Browsing.run(%{command: "snapshot"}, context)

        assert {:error, "url timed out"} =
                 Browsing.run(%{command: "screenshot", timeout_ms: 100}, context)

        assert {:ok, %{output: reopened}} = retry_browser_use(context, 100)
        refute reopened == first
        refute File.exists?(first)
      end)
    end

    test "maps a CLI non-zero exit to a descriptive error" do
      fake_bin("#!/bin/sh\necho 'element not found'\nexit 4\n")

      assert {:error, message} = run_browser(%{command: "click", selector: "@e9"}, %{})
      assert message =~ "click failed (exit 4)"
      assert message =~ "element not found"
    end

    test "maps a missing binary to an install hint" do
      System.put_env("AGENT_BROWSER_BIN", "/nonexistent/agent-browser")

      assert {:error, message} = run_browser(%{command: "snapshot"}, %{})
      assert message =~ "agent-browser not installed"
    end

    test "maps a timeout" do
      fake_bin(~s(#!/bin/sh\nsleep 5\n))

      assert {:error, "open timed out"} =
               run_browser(%{command: "open", url: "https://slow.test", timeout_ms: 50}, %{})
    end

    test "honors AGENT_BROWSER_TIMEOUT_MS as the default timeout" do
      System.put_env("AGENT_BROWSER_TIMEOUT_MS", "60")
      fake_bin(~s(#!/bin/sh\nsleep 5\n))

      # No per-call timeout_ms → the env-derived default applies.
      assert {:error, "snapshot timed out"} = run_browser(%{command: "snapshot"}, %{})
    end
  end
end
