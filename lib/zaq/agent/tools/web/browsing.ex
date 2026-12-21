defmodule Zaq.Agent.Tools.Web.Browsing do
  @moduledoc """
  Drives a real browser to accomplish web tasks — navigate a site, read the page,
  find and fill a form, submit it.

  This action is a **thin, safe proxy** over the
  [`agent-browser`](https://github.com/vercel-labs/agent-browser) CLI. Each call
  runs one browser command per call (except `screenshot`, which first reads the
  current URL) and returns compact output; the agent's own LLM tool-calling loop
  drives the sequence:

      open   → navigate to a URL
      snapshot → get the accessibility tree with refs (`@e1`, `@e2`, …)
      fill   → fill an input by ref or CSS selector
      click / press → submit the form

  The `agent-browser` daemon is **stateful** and persists between calls, so a
  multi-step task uses the same `session` within one request. The request holder
  releases those sessions when the request ends.

  ## Safety

  - Only a fixed **allowlist** of subcommands is permitted (no `eval`, `mcp`,
    `plugin`, or filesystem commands).
  - Every argument (url, selector, text, …) is passed as a **separate process
    argument** — never interpolated into a shell string — so command injection is
    impossible.
  - Global Web browsing settings define the allowed hosts. An agent cannot
    change the policy by supplying tool arguments or environment variables.
  - Screenshot folder/file Actions use ActionContract, inheriting the caller's
    trace route without changing document inputs, permissions or retry policy.

  ## Example

      context = %{run_id: "r1", request_id: "r1"}
      Browsing.run(%{command: "open", url: "https://example.com"}, context)
      Browsing.run(%{command: "snapshot"}, context)
      #=> {:ok, %{command: "snapshot",
      #           output: "- textbox \\"Email\\" [ref=e2]\\n- button \\"Send\\" [ref=e5]"}}
      Browsing.run(%{command: "fill", selector: "@e2", text: "me@acme.com"}, context)
      # A submit button is often below the fold — scroll it in before clicking.
      Browsing.run(%{command: "scrollintoview", selector: "@e5"}, context)
      Browsing.run(%{command: "click", selector: "@e5"}, context)
      # Never trust the click — verify the effect landed.
      Browsing.run(%{command: "url"}, context)
      #=> {:ok, %{command: "url", output: "https://.../formResponse"}}  # submitted
  """

  # Subcommand allowlist → arity spec. Never spawn anything outside this map.
  # Keep in sync with the agent-browser CLI surface (`agent-browser --help`).
  @commands %{
    "open" => [],
    "snapshot" => [],
    "close" => [],
    "url" => [],
    "screenshot" => [],
    "wait" => [:wait_for],
    "text" => [:selector],
    "scrollintoview" => [:selector],
    "click" => [:selector],
    "check" => [:selector],
    "uncheck" => [:selector],
    "fill" => [:selector, :text],
    "type" => [:selector, :text],
    "select" => [:selector, :value],
    "press" => [:key]
  }

  @schema Zoi.object(
            %{
              command:
                Zoi.enum(@commands |> Map.keys() |> Enum.sort(),
                  description: "Allowlisted browser command to execute."
                ),
              url: Zoi.string(description: "URL for open.") |> Zoi.optional(),
              selector:
                Zoi.string(description: "Element ref from the latest snapshot or CSS selector.")
                |> Zoi.optional(),
              text: Zoi.string(description: "Text for fill/type.") |> Zoi.optional(),
              value: Zoi.string(description: "Option value for select.") |> Zoi.optional(),
              key: Zoi.string(description: "Key for press (e.g. Enter, Tab).") |> Zoi.optional(),
              wait_for:
                Zoi.string(description: "CSS selector or millisecond count for wait.")
                |> Zoi.optional(),
              session:
                Zoi.string(
                  description:
                    "Browser session id. Reuse it across calls; if omitted, keep omitting it."
                )
                |> Zoi.optional(),
              timeout_ms:
                Zoi.integer(description: "Positive per-command timeout in milliseconds.")
                |> Zoi.optional()
            },
            unrecognized_keys: :error
          )
          |> Zoi.refine({__MODULE__, :validate_input, []})

  @output_schema Zoi.object(
                   %{
                     command: Zoi.string(description: "The command that ran."),
                     output: Zoi.string(description: "Compact browser output."),
                     record:
                       Zaq.Contracts.Record.zoi_type(
                         description: "Canonical stored screenshot Record, on screenshot success."
                       )
                       |> Zoi.optional()
                   },
                   unrecognized_keys: :error
                 )
                 |> Zoi.refine({__MODULE__, :validate_output, []})

  use Zaq.Engine.Workflows.Action,
    name: "web_browsing",
    description:
      "Drive a real browser, one command per call. Use `open`, then `snapshot` for " <>
        "interactive refs or `text` with selector `body` for readable content. " <>
        "Interact using refs from the latest snapshot; `wait` and snapshot again " <>
        "if content is still loading. Keep the same explicit session for the whole " <>
        "task; if no session was supplied, keep omitting it instead of inventing " <>
        "one later. A successful `open` or `click` does not prove the intended page " <>
        "loaded or a submission worked: check `url` and page text. For an empty or " <>
        "Blocked snapshot, read `text` with selector `body` to diagnose it. " <>
        "The administrator controls allowed domains; do not attempt to override them. " <>
        "Use `screenshot` to store a viewport PNG in the administrator's datasource; " <>
        "if storage fails, no screenshot has been saved.",
    schema: @schema,
    output_schema: @output_schema

  require Logger

  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.CreateDocument
  alias Zaq.Agent.Tools.Web.CloseBrowserSession
  alias Zaq.Event
  alias Zaq.Events.Helper
  alias Zaq.Events.TrustedContext
  alias Zaq.NodeRouter
  alias Zaq.ResourceLifecycle.Events, as: ResourceEvents
  alias Zaq.System.Command
  alias Zaq.System.WebBrowsingConfig

  @max_screenshot_bytes 10 * 1024 * 1024
  @max_socket_path_bytes 103
  @png_signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  # Headroom added to the per-command self-timeout when declaring the react
  # per-tool budget (see `tool_timeout_ms/0`), so a slow command surfaces a
  # graceful error to the LLM instead of the harness aborting the whole run.
  @react_timeout_headroom_ms 30_000

  @impl Jido.Action
  def run(params, context) when is_map(params) do
    command = params |> Map.get(:command) |> to_string()

    with {:ok, required} <- fetch_command(command),
         :ok <- validate_required(command, required, params),
         {:ok, holder} <- resource_holder(context),
         {:ok, name} <- session(params, context) do
      Logger.info("[web_browsing] #{command}")
      identity = {:browser_session, {node(), holder, name}}
      run_command(command, params, context, identity, holder, name)
    end
  end

  defp run_command("close", _params, _context, identity, holder, _name) do
    case NodeRouter.dispatch(ResourceEvents.close(identity, holder)).response do
      {:ok, %{output: output}} -> handle_response({:ok, output}, "close")
      :ok -> handle_response({:ok, ""}, "close")
      error -> error
    end
  end

  defp run_command(command, params, context, identity, holder, name) do
    with {:ok, base_args} <- build_command_args(command, params),
         {:ok, config} <- configured_config(context) do
      timeout_ms = params[:timeout_ms] || default_timeout_ms()

      use_session(identity, holder, name, context, fn session ->
        execute_command(command, base_args, session, timeout_ms, context, config)
      end)
    end
  end

  defp use_session({type, id}, holder, name, context, fun) do
    generation = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    token = make_ref()
    binary = System.get_env("AGENT_BROWSER_BIN") || "agent-browser"

    session = %{
      name: name,
      binary: System.find_executable(binary) || binary,
      socket_dir: Path.join(socket_root(), "zaq-ab-" <> generation)
    }

    registration =
      ResourceEvents.register(
        {type, id, generation},
        holder,
        CloseBrowserSession.event(session),
        Map.get(context, :resource_owners, []),
        {token, self()}
      )

    with {:ok, %{resource: resource, cleanup_event: %{request: session}}} <-
           NodeRouter.dispatch(registration).response do
      {outcome, result} = run_registered_session(resource, token, session, fun)
      NodeRouter.dispatch(ResourceEvents.settle(resource, token, outcome))
      result
    end
  end

  defp run_registered_session(resource, token, session, fun) do
    case prepare_socket_dir(session) do
      :ok -> fun.(session)
      {:error, _} = error -> {:release, error}
    end
  catch
    kind, reason ->
      NodeRouter.dispatch(ResourceEvents.settle(resource, token, :release))
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp prepare_socket_dir(%{socket_dir: dir, name: name}) do
    with :ok <- validate_socket_path(Path.join(dir, name <> ".sock")),
         :ok <- File.mkdir_p(Path.dirname(dir)) do
      case File.mkdir(dir) do
        :ok -> File.chmod(dir, 0o700)
        {:error, :eexist} -> :ok
        error -> error
      end
    end
  end

  defp validate_socket_path(path) when byte_size(path) <= @max_socket_path_bytes, do: :ok

  defp validate_socket_path(_path),
    do:
      {:error, "Browser socket path is too long; use a shorter socket directory or session name"}

  defp socket_root do
    case System.get_env("AGENT_BROWSER_SOCKET_DIR") do
      root when is_binary(root) and root != "" -> Path.expand(root)
      _ -> "/tmp"
    end
  end

  @doc "Validates command-specific arguments and the positive timeout for Zoi input parsing."
  def validate_input(%{command: command} = params, _opts) do
    with {:ok, required} <- fetch_command(command),
         :ok <- validate_required(command, required, params) do
      case Map.get(params, :timeout_ms) do
        nil -> :ok
        timeout when is_integer(timeout) and timeout > 0 -> :ok
        _ -> {:error, "timeout_ms must be positive"}
      end
    end
  end

  @doc "Requires a canonical screenshot Record in a successful screenshot result."
  def validate_output(%{command: "screenshot", record: %Zaq.Contracts.Record{}}, _opts),
    do: :ok

  def validate_output(%{command: "screenshot"}, _opts),
    do: {:error, "screenshot result requires a canonical record"}

  def validate_output(_result, _opts), do: :ok

  defp fetch_command(command) do
    case Map.fetch(@commands, command) do
      {:ok, required} -> {:ok, required}
      :error -> {:error, "unsupported command: #{command}. Allowed: #{allowed_commands()}"}
    end
  end

  defp validate_required(command, required, params) do
    missing = Enum.reject(required, fn field -> present?(Map.get(params, field)) end)

    case missing do
      [] -> :ok
      fields -> {:error, "#{command} requires: #{Enum.map_join(fields, ", ", &to_string/1)}"}
    end
  end

  # Positional args per command. The optional `open` url is appended only when
  # present. `snapshot -i` yields the ref-annotated accessibility tree; `text`
  # maps to the CLI's `get text <selector>`.
  defp build_command_args("snapshot", _params), do: {:ok, ["snapshot", "-i"]}
  defp build_command_args("open", params), do: {:ok, ["open"] ++ optional(params, :url)}
  defp build_command_args("screenshot", _params), do: {:ok, ["screenshot"]}
  defp build_command_args("url", _params), do: {:ok, ["get", "url"]}
  defp build_command_args("wait", params), do: {:ok, ["wait", get(params, :wait_for)]}
  defp build_command_args("text", params), do: {:ok, ["get", "text", get(params, :selector)]}

  defp build_command_args("scrollintoview", params),
    do: {:ok, ["scrollintoview", get(params, :selector)]}

  defp build_command_args("click", params), do: {:ok, ["click", get(params, :selector)]}
  defp build_command_args("check", params), do: {:ok, ["check", get(params, :selector)]}
  defp build_command_args("uncheck", params), do: {:ok, ["uncheck", get(params, :selector)]}

  defp build_command_args("fill", params),
    do: {:ok, ["fill", get(params, :selector), get(params, :text)]}

  defp build_command_args("type", params),
    do: {:ok, ["type", get(params, :selector), get(params, :text)]}

  defp build_command_args("select", params),
    do: {:ok, ["select", get(params, :selector), get(params, :value)]}

  defp build_command_args("press", params), do: {:ok, ["press", get(params, :key)]}

  defp resource_holder(%{request_id: id}) when is_binary(id) and byte_size(id) > 0,
    do: {:ok, {:jido_request, id}}

  defp resource_holder(_context), do: {:error, :holder_required}

  defp session(params, context) do
    case params[:session] || context_id(context) do
      nil ->
        {:error, :browser_session_required}

      name when is_binary(name) ->
        if Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, name),
          do: {:ok, name},
          else: {:error, :invalid_browser_session}

      _ ->
        {:error, :invalid_browser_session}
    end
  end

  defp context_id(context) do
    case Map.get(context, :run_id) || Map.get(context, "run_id") || Map.get(context, :request_id) do
      id when is_binary(id) and id != "" -> id
      id when is_integer(id) -> to_string(id)
      _ -> nil
    end
  end

  defp configured_config(context) do
    request = Event.new(%{}, :engine, opts: [action: :system_config_get_web_browsing_config])
    router = Map.get(context, :node_router, NodeRouter)

    case router.dispatch(request) do
      %Event{response: {:ok, %WebBrowsingConfig{allowed_domains: domains} = config}}
      when is_binary(domains) ->
        {:ok, config}

      _ ->
        {:error, "Web browsing policy unavailable; browser command not executed"}
    end
  end

  defp execute_command("screenshot", _args, session, timeout_ms, context, config) do
    case save_screenshot(session, timeout_ms, context, config) do
      {:command_error, stage, error} ->
        {command_disposition("screenshot", error), screenshot_error(stage, error)}

      result ->
        {:keep, result}
    end
  end

  defp execute_command(command, args, session, timeout_ms, _context, config) do
    result = browser_command(session, args, config.allowed_domains, timeout_ms)
    {command_disposition(command, result), handle_response(result, command)}
  end

  defp command_disposition("open", {:error, _}), do: :release
  defp command_disposition(_command, {:error, %{exit_code: :timeout}}), do: :release
  defp command_disposition(_command, _result), do: :keep

  defp browser_command(session, args, domains, timeout_ms) do
    result =
      Command.run(
        session.binary,
        args ++ ["--allowed-domains", domains, "--session", session.name],
        env: CloseBrowserSession.environment(session),
        timeout_ms: min(max(timeout_ms, 1), 300_000),
        log_label: "agent-browser"
      )

    case result do
      {:error, %{output: output} = failure} ->
        output =
          :binary.replace(output, session.socket_dir, "[browser socket directory]", [:global])

        {:error, %{failure | output: output}}

      success ->
        success
    end
  end

  defp save_screenshot(session, timeout_ms, context, config) do
    with :ok <- validate_destination(config),
         {:ok, url} <-
           screenshot_command(session, ["get", "url"], timeout_ms, config.allowed_domains),
         {:ok, host, slug} <- screenshot_page(url),
         {:ok, folder} <- screenshot_folder(config, host, context) do
      path =
        Path.join(
          System.tmp_dir!(),
          "zaq-browser-#{Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)}.png"
        )

      try do
        with {:ok, _output} <-
               screenshot_command(
                 session,
                 ["screenshot", path],
                 timeout_ms,
                 config.allowed_domains
               ),
             {:ok, content} <- screenshot_bytes(path),
             {:ok, record} <- upload_screenshot(config, folder, slug, content, context) do
          {:ok, %{command: "screenshot", output: "Screenshot saved", record: record}}
        end
      after
        File.rm(path)
      end
    end
  end

  defp screenshot_command(session, args, timeout_ms, domains) do
    case browser_command(session, args, domains, timeout_ms) do
      {:ok, _output} = success -> success
      {:error, _failure} = error -> {:command_error, args, error}
    end
  end

  defp screenshot_error(["get", "url"], error), do: handle_response(error, "url")

  defp screenshot_error(["screenshot", _path], {:error, %{exit_code: :timeout}}),
    do: {:error, "Screenshot capture timed out"}

  defp screenshot_error(["screenshot", _path], {:error, %{exit_code: :enoent}}),
    do: {:error, "Screenshot capture failed: agent-browser not installed"}

  defp screenshot_error(["screenshot", path], {:error, %{exit_code: code, output: output}}),
    do:
      {:error, "Screenshot capture failed (exit #{code}): #{capture_error_detail(output, path)}"}

  defp capture_error_detail(output, path) when is_binary(output) do
    details =
      if String.valid?(output), do: output, else: "agent-browser returned non-text output"

    details =
      details
      |> String.replace(path, "[temporary screenshot]")
      |> String.replace(~r/\x1B\[[0-9;]*m/, "")
      |> String.replace(~r{https?://[^\s"'<>]+}i, "[page URL]")
      |> String.replace(~r{(?:/private)?/(?:tmp|var|Users|home)/[^\s"']+}, "[local path]")
      |> String.replace(
        ~r/\b(?:bearer|token|password|secret|api[_-]?key)[=: ]+[^\s"']+/i,
        "[redacted]"
      )
      |> String.replace(~r/[\x00-\x1f\x7f]+/, " ")
      |> String.slice(0, 240)
      |> String.trim()

    if details == "", do: "agent-browser did not report a reason", else: details
  end

  defp validate_destination(%WebBrowsingConfig{provider: provider, config_id: id} = config)
       when is_binary(provider) and is_integer(id) and id > 0 do
    if config.folder_id || config.folder_path,
      do: :ok,
      else: {:error, "Screenshot destination is not configured"}
  end

  defp validate_destination(_), do: {:error, "Screenshot destination is not configured"}

  defp screenshot_page(url) do
    uri = url |> String.trim() |> URI.parse()

    if uri.scheme in ["http", "https"] and valid_page_host?(uri.host) and
         is_nil(uri.userinfo) do
      host =
        uri.host
        |> String.downcase()
        |> String.replace(":", "-")
        |> String.replace(~r/[^a-z0-9.-]/, "-")
        |> String.slice(0, 253)

      slug =
        (uri.path || "")
        |> URI.decode()
        |> String.downcase()
        |> String.replace(~r/[^a-z0-9]+/, "-")
        |> String.trim("-")
        |> String.slice(0, 80)

      {:ok, host, if(slug == "", do: "home", else: slug)}
    else
      {:error, "Screenshot requires a current HTTP(S) page"}
    end
  rescue
    _ -> {:error, "Screenshot requires a valid HTTP(S) page"}
  end

  defp valid_page_host?(host) when is_binary(host) do
    dns? =
      host
      |> String.split(".")
      |> Enum.all?(fn label ->
        byte_size(label) in 1..63 and
          Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/i, label)
      end)

    ipv6? = String.contains?(host, ":") and Regex.match?(~r/\A[0-9a-f:]+\z/i, host)
    byte_size(host) <= 253 and (dns? or ipv6?)
  end

  defp valid_page_host?(_), do: false

  defp screenshot_bytes(path) do
    with {:ok, %{size: size, type: :regular}} <- File.stat(path),
         true <- size >= byte_size(@png_signature) and size <= @max_screenshot_bytes,
         {:ok, content} <- File.read(path),
         true <- binary_part(content, 0, byte_size(@png_signature)) == @png_signature do
      {:ok, content}
    else
      _ -> {:error, "Screenshot file missing, too large or not a valid PNG"}
    end
  end

  defp screenshot_folder(config, host, context) do
    with {:ok, records} <- list_folders(config, context) do
      case Enum.find(records, &(Map.get(&1, :kind) == :folder and Map.get(&1, :name) == host)) do
        nil -> create_screenshot_folder(config, host, context)
        folder -> {:ok, folder}
      end
    end
  end

  defp list_folders(config, context) do
    parent = config.folder_id || config.folder_path

    request = %{
      provider: config.provider,
      params: %{
        "config_id" => config.config_id,
        "filters" => %{"parent" => parent},
        "include_permissions" => false
      }
    }

    case Helper.build_and_dispatch_invoke_event(
           :channels,
           request,
           :data_source_list_files,
           TrustedContext.event_builder_opts(context)
         ) do
      %Event{response: {:ok, %{records: records, pagination: page}}} when is_list(records) ->
        if Map.get(page || %{}, :has_more?, false) or Map.get(page || %{}, :truncated?, false),
          do: {:error, "Screenshot destination folder listing is incomplete"},
          else: {:ok, records}

      %Event{response: {:ok, %{records: records}}} when is_list(records) ->
        {:ok, records}

      _ ->
        {:error, "Screenshot destination folder could not be listed"}
    end
  end

  defp create_screenshot_folder(config, host, context) do
    case ActionContract.execute(CreateDocument, folder_params(config, host), context,
           max_retries: 0
         ) do
      {:ok, %{record: %{id: id} = folder}} when is_binary(id) and id != "" ->
        {:ok, folder}

      _ ->
        # A concurrent writer may have created the same folder. Check once;
        # never retry the create or overwrite an unrelated item.
        with {:ok, records} <- list_folders(config, context),
             %{kind: :folder} = folder <- Enum.find(records, &(Map.get(&1, :name) == host)) do
          {:ok, folder}
        else
          _ -> {:error, "Screenshot destination folder could not be created"}
        end
    end
  end

  defp folder_params(config, name) do
    %{
      provider: config.provider,
      config_id: to_string(config.config_id),
      parent_id: config.folder_id,
      path: config.folder_path,
      name: name,
      kind: "folder"
    }
    |> reject_nil_values()
  end

  defp upload_screenshot(config, folder, slug, content, context) do
    now = DateTime.utc_now()

    timestamp =
      Calendar.strftime(now, "%Y%m%dT%H%M%S") <>
        (now.microsecond
         |> elem(0)
         |> div(1000)
         |> Integer.to_string()
         |> String.pad_leading(3, "0")) <> "Z"

    random = Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    name = "#{slug}--#{timestamp}--#{random}.png"

    params =
      %{
        provider: config.provider,
        config_id: to_string(config.config_id),
        parent_id: folder.id,
        path: folder.path,
        name: name,
        content: Base.encode64(content),
        encoding: "base64",
        mime_type: "image/png"
      }
      |> reject_nil_values()

    case ActionContract.execute(CreateDocument, params, context) do
      {:ok, %{record: %{id: id} = record}} when is_binary(id) and id != "" -> {:ok, record}
      _ -> {:error, "Screenshot could not be saved to the configured destination"}
    end
  end

  defp reject_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp optional(params, field) do
    case get(params, field) do
      value when is_binary(value) and value != "" -> [value]
      _ -> []
    end
  end

  defp get(params, field), do: to_string(Map.get(params, field))

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)

  defp allowed_commands, do: @commands |> Map.keys() |> Enum.sort() |> Enum.join(", ")

  @doc """
  Minimum per-tool react execution timeout (ms) an agent needs while this tool is
  enabled.

  Read generically by `Zaq.Agent.Factory` (via an optional `tool_timeout_ms/0`
  convention) so no per-tool knowledge lives in the factory. A browser command
  drives a real Chrome and a cold `open` can exceed jido_ai's 15s default per-tool
  timeout, which would abort the whole run; this is the per-command self-timeout
  plus headroom so the tool instead returns a graceful error the LLM can act on.
  """
  @spec tool_timeout_ms() :: pos_integer()
  def tool_timeout_ms, do: default_timeout_ms() + @react_timeout_headroom_ms

  # Default per-command timeout from AGENT_BROWSER_TIMEOUT_MS; a missing or
  # malformed value falls back to the shared `Command.default_timeout_ms/0`
  # (single source of truth) rather than raising or duplicating the literal.
  defp default_timeout_ms do
    with value when is_binary(value) <- System.get_env("AGENT_BROWSER_TIMEOUT_MS"),
         {ms, _} <- Integer.parse(value) do
      ms
    else
      _ -> Command.default_timeout_ms()
    end
  end

  defp handle_response({:ok, output}, command), do: {:ok, %{command: command, output: output}}

  defp handle_response({:error, %{exit_code: :enoent, output: output}}, _command),
    do: {:error, "agent-browser not installed: #{output}"}

  defp handle_response({:error, %{exit_code: :timeout}}, command),
    do: {:error, "#{command} timed out"}

  defp handle_response({:error, %{exit_code: code, output: output}}, command),
    do: {:error, "#{command} failed (exit #{code}): #{output}"}
end
