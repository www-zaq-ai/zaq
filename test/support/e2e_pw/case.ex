defmodule Zaq.E2EPw.Case do
  @moduledoc """
  Case template for the browser journeys in `test/e2e_pw`.

  The app runs in the test VM (`E2E=1`: the endpoint serves on :4002), so each test gets its
  own SQL sandbox, as a `Zaq.DataCase` test does, and the browser joins it: its context sends
  the sandbox's metadata as the user agent, which `Zaq.E2E.Sandbox` uses to allow the requests
  and LiveViews. Each test then has

    * `admin`: a super admin of its own (`Zaq.E2EPw.Fixtures.admin!/1`), logged in on the
      `context` (`log_in!/3`);
    * `context` and `page`: of the configured device, recorded as `Playwright.Case` does;
    * the user portal stubbed (`Zaq.E2E.PortalStub`);
    * Oban in manual mode, as in the unit tests: a journey that needs background jobs runs
      their queues in its sandbox (`run_queues/1`).

  `async: true` modules run at once, each test in a private sandbox. Modules that need state
  no sandbox isolates are `async: false`: their tests run one at a time, after the async ones,
  and share the sandbox with every process, as in `Zaq.DataCase`. That state is node-wide
  processes and the documents volume (`tmp/e2e_documents`): its files are on disk, their
  catalog in the database, so only `async: false` tests may change it, and the files and
  folders such a test adds are removed when it ends.

  The project, and so the device and browser, comes from `E2E_AUTH_BROWSER` (chromium,
  firefox or webkit): `project/0`.
  """

  use ExUnit.CaseTemplate
  use Playwright.Test

  import ExUnit.Assertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Playwright.{APIRequestContext, APIResponse, Browser, BrowserContext}
  alias Playwright.Test.BrowserPool
  alias Zaq.E2E.PortalStub
  alias Zaq.E2EPw.{Baseline, Fixtures}

  @devices %{
    "chromium" => "Desktop Chrome",
    "firefox" => "Desktop Firefox",
    "webkit" => "Desktop Safari"
  }

  @doc "The config's project of `E2E_AUTH_BROWSER` (one per CI leg): `journeys-<browser>`."
  def project do
    browser = System.get_env("E2E_AUTH_BROWSER", "chromium")
    device = Map.get(@devices, browser) || raise "Unsupported E2E_AUTH_BROWSER=#{browser}"
    Playwright.Test.parameters([name: "journeys-#{browser}"] ++ Playwright.device(device))
  end

  using opts do
    opts = Keyword.put_new(opts, :parameterize, quote(do: [unquote(__MODULE__).project()]))

    quote do
      use Playwright.Test, unquote(opts)

      import Zaq.E2EPw.Case, only: [log_in!: 3, run_queues: 1]
      import Zaq.E2EPw.Fixtures

      alias Playwright.{APIRequestContext, APIResponse, Browser, BrowserContext, Expect}
      alias Playwright.{Keyboard, Locator, Mouse, Page, Test}
      alias Playwright.Test.BrowserPool

      @moduletag :e2e
    end
  end

  setup_all do
    %{browser: BrowserPool.browser(), browser_name: Playwright.Test.info().use.browser_name}
  end

  setup %{browser: browser} = tags do
    owner = Sandbox.start_owner!(Zaq.Repo, shared: not tags.async)
    PortalStub.stub()
    # The server's processes join the test's stubs through the sandbox owner.
    Req.Test.allow(Zaq.UserPortal.Client, self(), owner)

    metadata = Phoenix.Ecto.SQL.Sandbox.metadata_for(Zaq.Repo, owner)
    user_agent = Phoenix.Ecto.SQL.Sandbox.encode_metadata(metadata)
    context = Browser.new_context!(browser, user_agent: user_agent)

    # The context closes first: its LiveViews would log ownership errors once the owner is gone.
    on_exit(fn ->
      BrowserContext.close(context)
      Sandbox.stop_owner(owner)
    end)

    unless tags.async, do: remove_new_documents_on_exit()
    admin = Fixtures.admin!()
    log_in!(context, admin.username, Fixtures.password())
    %{context: context, page: BrowserContext.new_page!(context), admin: admin}
  end

  @doc "Signs the `context` in to the back office through `POST /bo/session`, as the login form."
  def log_in!(context, username, password) do
    request = BrowserContext.request(context)
    login_page = request |> APIRequestContext.get!("/bo/login") |> APIResponse.text!()
    [_, csrf_token] = Regex.run(~r/<meta name="csrf-token" content="([^"]+)"/, login_page)

    response =
      APIRequestContext.post!(request, "/bo/session",
        form: %{"_csrf_token" => csrf_token, "username" => username, "password" => password},
        max_redirects: 0
      )

    assert APIResponse.status(response) == 302
    refute APIResponse.headers(response)["location"] =~ "/bo/login"
    :ok
  end

  defp remove_new_documents_on_exit do
    root = Baseline.documents_root()
    before = MapSet.new(Path.wildcard(Path.join(root, "**")))

    on_exit(fn ->
      for path <- Path.wildcard(Path.join(root, "**")), path not in before, do: File.rm_rf!(path)
    end)
  end

  @doc """
  Runs the Oban `queues` in the test's sandbox until the test ends, as the server's queues
  would: a process drains them every 100 ms (with their scheduled jobs and the jobs they
  insert).
  """
  def run_queues(queues) do
    test = self()

    ExUnit.Callbacks.start_supervised!(
      {Task,
       fn ->
         Sandbox.allow(Zaq.Repo, test, self())
         drain_loop(queues)
       end},
      id: {__MODULE__, :queues}
    )

    :ok
  end

  defp drain_loop(queues) do
    for queue <- queues do
      Oban.drain_queue(
        queue: queue,
        with_recursion: true,
        with_scheduled: true,
        with_safety: true
      )
    end

    Process.sleep(100)
    drain_loop(queues)
  end
end
