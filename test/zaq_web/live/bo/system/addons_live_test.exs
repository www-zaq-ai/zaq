defmodule ZaqWeb.Live.BO.System.AddonsLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.TimezoneTestHelpers

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ActionProtocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayHello,
    LicenseDetail,
    LicenseEntitlement,
    LicenseError,
    LicenseFileResult,
    LicenseImportResult,
    LicensePage,
    LicenseParameter,
    LicenseSummary,
    UploadLicense
  }

  alias Zaq.ExtensionGateway

  @moduletag capture_log: true

  setup context do
    directory = Path.join(System.tmp_dir!(), "zl-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    hello = %GatewayHello{
      selected_version: 1,
      capabilities: Map.get(context, :capabilities, base_capabilities()),
      max_envelope_bytes: 262_144,
      action_limits: ActionProtocol.offer(262_144)
    }

    gateway = ExtensionGateway.start!(directory, hello: {:hello, hello})
    runtime = start_supervised!({Extension, name: nil, settings: settings})
    previous_runtime = Application.fetch_env(:zaq, :extension_runtime)
    Application.put_env(:zaq, :extension_runtime, runtime)

    on_exit(fn ->
      case previous_runtime do
        {:ok, pid} -> Application.put_env(:zaq, :extension_runtime, pid)
        :error -> Application.delete_env(:zaq, :extension_runtime)
      end

      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    assert_receive {:gateway_request, ^gateway, _, _}, 2_000
    %{gateway: gateway}
  end

  test "a non-super-admin can see the Add-ons introduction but cannot request license history", %{
    conn: conn,
    gateway: gateway
  } do
    user = user_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})

    assert {:ok, view, _html} = live(conn, ~p"/bo/addons")
    render_async(view)
    assert has_element?(view, "#addons-intro")
    refute has_element?(view, "#addons-extension-health")
    refute has_element?(view, "#gateway-licenses")
    refute has_element?(view, "#gateway-license-fetch")
    refute_receive {:gateway_license_request, ^gateway, _, _}
  end

  test "the add-ons introduction, feature examples and sales links are visible without license access",
       %{conn: conn} do
    user = user_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})

    {:ok, view, _html} = live(conn, ~p"/bo/addons")

    assert has_element?(view, "#addons-intro h2", "Unlock the full power of ZAQ")

    assert has_element?(
             view,
             "#request-addons[href='mailto:sales@zaq.ai?subject=Add-on%20Request&body=Company%20Name:%0AContact%20Name:%0ANumber%20of%20Users:%0A']",
             "Request Add-ons"
           )

    for {id, name} <- [
          {"ontology", "Ontology Management"},
          {"knowledge-gap", "Knowledge Gap Detection"},
          {"knowledge-update", "Knowledge Update"},
          {"document-update", "Document Update"}
        ] do
      assert has_element?(view, "#addon-example-#{id} h3", name)
    end

    assert has_element?(
             view,
             "#addons-contact-sales[href='mailto:sales@zaq.ai?subject=Add-on%20Request']",
             "Contact Sales"
           )

    refute has_element?(view, "#gateway-license-upload")
  end

  @tag capabilities: ["health.v1"]
  test "older peers preserve BO navigation and disable both commands", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")

    assert render_async(view) =~ "does not support license management"

    assert has_element?(
             view,
             "#header-settings-license-link[href='/bo/addons'][aria-current=page]",
             "Add-ons"
           )

    refute has_element?(view, "#gateway-licenses-heading")
    refute has_element?(view, "#addons-extension-health")
    assert has_element?(view, "#addons-intro #gateway-license-picker", "Select .zaqlic file…")
    assert has_element?(view, "#gateway-license-picker input[type=file][disabled]")
    assert has_element?(view, "#gateway-license-upload button[type=submit][disabled]")
    assert has_element?(view, "#gateway-license-fetch[disabled]")
    refute_receive {:gateway_license_request, ^gateway, _, _}
  end

  test "the .zaqlic picker is in the first fold and shows the chosen file", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "empty"})
    assert render_async(view) =~ "No licenses in this snapshot"

    assert has_element?(view, "#addons-intro #gateway-license-picker", "Select .zaqlic file…")
    assert has_element?(view, "#gateway-license-picker input[accept='.zaqlic']:not([disabled])")
    assert has_element?(view, "#gateway-license-history-header h2", "Loaded on this Gateway")
    assert has_element?(view, "#gateway-license-history-header #gateway-license-fetch")
    refute has_element?(view, "#addons-intro #gateway-license-fetch")

    upload =
      file_input(view, "#gateway-license-upload", :license, [
        %{name: "example.zaqlic", content: "opaque example", type: "application/octet-stream"}
      ])

    assert render_upload(upload, "example.zaqlic") =~ "example.zaqlic"
    assert has_element?(view, "#gateway-license-picker", "example.zaqlic")
    assert has_element?(view, "#gateway-license-upload button[type=submit]:not([disabled])")
    refute_receive {:gateway_license_request, ^gateway, _, _}
  end

  test "inspect is read-only, preserves false values and reloads a stale page", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    current = summary(:ACTIVE, true)
    upcoming = summary(:SCHEDULED, false)
    archived = summary(:SUPERSEDED, false)

    reply(gateway, :list, %LicensePage{
      snapshot: "one",
      items: [current, upcoming, archived],
      next_cursor: "two"
    })

    reply(gateway, :inspect, %LicenseDetail{snapshot: "one", item: current})
    assert render_async(view) =~ "Add-ons for the current license"
    assert has_element?(view, "#gateway-license-list", "Upcoming")
    assert has_element?(view, "#gateway-license-list", "Current")
    assert has_element?(view, "#gateway-license-fetch[disabled]")
    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:inspect, _}}}

    view
    |> element(
      "button[aria-label='View add-ons for license #{archived.license_id}']",
      "View add-ons"
    )
    |> render_click()

    id = archived.license_id

    assert_receive {:gateway_license_request, ^gateway, call,
                    %{operation: {:inspect, %{snapshot: "one", license_id: ^id}}}}

    ExtensionGateway.reply_to_license(
      gateway,
      call,
      {:inspect,
       %LicenseDetail{
         snapshot: "one",
         item: archived,
         entitlements: %{
           "example.seats" => %LicenseEntitlement{
             version: 1,
             required: true,
             parameters: %{"export" => %LicenseParameter{value: {:boolean_value, false}}}
           }
         }
       }}
    )

    assert render_async(view) =~ "Not effective in this snapshot"
    assert has_element?(view, "#gateway-license-detail code", "false")
    assert has_element?(view, "#gateway-license-detail dt", "Not reported")
    refute has_element?(view, "#license-entitlements-supported")
    refute has_element?(view, "#license-entitlements-unavailable")
    refute has_element?(view, "#license-compatibility-warning")
    assert has_element?(view, "#gateway-license-list", "Current")

    view |> element("button", "Next page") |> render_click()

    assert_receive {:gateway_license_request, ^gateway, call,
                    %{operation: {:list, %{snapshot: "one", cursor: "two"}}}}

    ExtensionGateway.reply_to_license(gateway, call, {:error, %LicenseError{code: :STALE}})
    reply(gateway, :list, %LicensePage{snapshot: "new", items: [current]})
    assert render_async(view) =~ "The selected snapshot expired"
    refute has_element?(view, "#gateway-license-detail")
    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:upload, _}}}
  end

  @tag capabilities:
         ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1 licensing.fetch.v1)
  test "shows all entitlement compatibility results without blocking an active license or Fetch",
       %{conn: conn, gateway: gateway} do
    current = summary(:ACTIVE, true)
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "one", items: [current]})

    entitlements = %{
      "gateway.offline" => %LicenseEntitlement{version: 1, compatibility: :SUPPORTED},
      "example.unknown" => %LicenseEntitlement{
        version: 2,
        required: true,
        compatibility: :UNKNOWN,
        parameters: %{
          "export" => %LicenseParameter{value: {:boolean_value, false}},
          "limit" => %LicenseParameter{value: {:integer_value, 0}}
        }
      },
      "example.version" => %LicenseEntitlement{version: 5, compatibility: :UNSUPPORTED_VERSION},
      "example.parameters" => %LicenseEntitlement{version: 1, compatibility: :INVALID_PARAMETERS},
      "example.older_peer" => %LicenseEntitlement{version: 1}
    }

    current_id = current.license_id

    assert_receive {:gateway_license_request, ^gateway, call,
                    %{operation: {:inspect, %{snapshot: "one", license_id: ^current_id}}}},
                   2_000

    ExtensionGateway.reply_to_license(
      gateway,
      call,
      {:inspect, %LicenseDetail{snapshot: "one", item: current, entitlements: entitlements}}
    )

    assert render_async(view) =~ "Effective in this snapshot"

    for {group, name, label} <- [
          {"supported", "gateway.offline", "Supported"},
          {"unavailable", "example.unknown", "Unknown"},
          {"unavailable", "example.version", "Unsupported version"},
          {"unavailable", "example.parameters", "Invalid parameters"},
          {"not_reported", "example.older_peer", "Not reported"}
        ] do
      entry =
        "#gateway-license-detail section[aria-labelledby='license-entitlements-#{group}'] dt"

      assert has_element?(view, entry <> " strong", name)
      assert has_element?(view, entry <> " .zaq-pill", label)
    end

    assert has_element?(view, "#license-compatibility-warning", "3 entitlements are unavailable")
    assert has_element?(view, "#gateway-license-detail dd", "v2 · Declared required")
    assert has_element?(view, "#gateway-license-detail dd code", "false")
    assert has_element?(view, "#gateway-license-detail dd code", "0")
    assert has_element?(view, "#gateway-license-list", "Current")
    assert has_element?(view, "#gateway-license-fetch:not([disabled])")

    view |> element("#gateway-license-fetch") |> render_click()
    reply(gateway, :fetch, %LicenseImportResult{results: []})
    reply(gateway, :list, %LicensePage{snapshot: "two", items: [current]})
    reply(gateway, :inspect, %LicenseDetail{snapshot: "two", item: current})
    assert render_async(view) =~ "Portal returned no applicable licenses"
    refute has_element?(view, "#license-compatibility-warning")
  end

  @tag capabilities:
         ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1 licensing.fetch.v1)
  test "a stale automatic Inspect reloads history without looping", %{
    conn: conn,
    gateway: gateway
  } do
    current = summary(:ACTIVE, true)
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "one", items: [current]})

    assert_receive {:gateway_license_request, ^gateway, call, %{operation: {:inspect, _}}}, 2_000
    ExtensionGateway.reply_to_license(gateway, call, {:error, %LicenseError{code: :STALE}})
    reply(gateway, :list, %LicensePage{snapshot: "two", items: [current]})

    assert render_async(view) =~ "The selected snapshot expired"
    assert has_element?(view, "#gateway-license-fetch:not([disabled])")
    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:inspect, _}}}

    view
    |> element("button[aria-label='View add-ons for license #{current.license_id}']")
    |> render_click()

    reply(gateway, :inspect, %LicenseDetail{snapshot: "two", item: current})
    assert render_async(view) =~ "Add-ons for the current license"
  end

  test "a history page with only archived licenses waits for selection", %{
    conn: conn,
    gateway: gateway
  } do
    archived = summary(:EXPIRED, false)
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "one", items: [archived]})

    assert render_async(view) =~ "Choose View add-ons"
    refute has_element?(view, "#gateway-license-detail")
    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:inspect, _}}}
  end

  test "formats history and detail timestamps in the configured timezone", %{
    conn: conn,
    gateway: gateway
  } do
    stub_system_timezone("GMT+05:30")

    item = %{
      summary(:ACTIVE, true)
      | not_before: DateTime.to_unix(~U[2026-03-13 20:05:07Z]),
        expires_at: DateTime.to_unix(~U[2026-04-15 19:45:11Z])
    }

    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "one", items: [item]})
    reply(gateway, :inspect, %LicenseDetail{snapshot: "one", item: item})
    refute render_async(view) =~ "All dates UTC"
    assert has_element?(view, "#gateway-license-list td", "2026-04-16 01:15:11")

    assert has_element?(view, "#gateway-license-detail dd", "2026-03-14 01:35:07")
    assert has_element?(view, "#gateway-license-detail dd", "2026-04-16 01:15:11")
  end

  test "accepts a bounded .zaqlic, reloads duplicate and uncertain outcomes without replay", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "empty"})
    assert render_async(view) =~ "No licenses in this snapshot"

    bytes = "opaque fixture\nwith trailing bytes"
    current = summary(:ACTIVE, true)

    for {outcome, label} <- [UNCHANGED: "Already loaded", OUTCOME_UNKNOWN: "Outcome unknown"] do
      upload =
        file_input(view, "#gateway-license-upload", :license, [
          %{name: "license.zaqlic", content: bytes, type: "application/octet-stream"}
        ])

      render_upload(upload, "license.zaqlic")
      view |> form("#gateway-license-upload") |> render_submit()

      assert_receive {:gateway_license_request, ^gateway, call,
                      %{operation: {:upload, %UploadLicense{artifact: ^bytes}}}}

      file = %LicenseFileResult{license_id: current.license_id, outcome: outcome}

      ExtensionGateway.reply_to_license(
        gateway,
        call,
        {:upload, %LicenseImportResult{results: [file]}}
      )

      reply(gateway, :list, %LicensePage{snapshot: "updated", items: [current]})
      reply(gateway, :inspect, %LicenseDetail{snapshot: "updated", item: current})

      assert render_async(view) =~ label
      assert has_element?(view, "#gateway-license-list", "Current")
      refute has_element?(view, "#gateway-license-upload button", "Remove file")
    end

    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:upload, _}}}
  end

  test "rejects legacy packages without sending any bytes to Gateway", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "empty"})
    assert render_async(view) =~ "No licenses in this snapshot"

    upload =
      file_input(view, "#gateway-license-upload", :license, [
        %{
          name: "old.zaq-license",
          content: "legacy package fixture",
          type: "application/octet-stream"
        }
      ])

    assert {:error, _} = render_upload(upload, "old.zaq-license")
    assert render(view) =~ "Choose a .zaqlic file."
    refute_receive {:gateway_license_request, ^gateway, _, %{operation: {:upload, _}}}
  end

  @tag capabilities:
         ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1 licensing.fetch.v1)
  test "fetch delegates to Gateway and reloads even if the result is empty", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "empty"})
    assert render_async(view) =~ "No licenses in this snapshot"

    view |> element("#gateway-license-fetch") |> render_click()
    reply(gateway, :fetch, %LicenseImportResult{results: []})
    reply(gateway, :list, %LicensePage{snapshot: "new"})
    assert render_async(view) =~ "Portal returned no applicable licenses"
  end

  @tag capabilities:
         ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1 licensing.fetch.v1)
  test "fetch shows Gateway's partial results and reloads installed history", %{
    conn: conn,
    gateway: gateway
  } do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/bo/addons")
    reply(gateway, :list, %LicensePage{snapshot: "empty"})
    assert render_async(view) =~ "No licenses in this snapshot"

    current = summary(:ACTIVE, true)

    results = [
      %LicenseFileResult{license_id: current.license_id, outcome: :ACTIVATED},
      %LicenseFileResult{license_id: Ecto.UUID.generate(), outcome: :UNAVAILABLE}
    ]

    view |> element("#gateway-license-fetch") |> render_click()
    reply(gateway, :fetch, %LicenseImportResult{results: results})
    reply(gateway, :list, %LicensePage{snapshot: "loaded", items: [current]})

    assert_receive {:gateway_license_request, ^gateway, call, %{operation: {:inspect, _}}}, 2_000
    ExtensionGateway.reply_to_license(gateway, call, {:error, %LicenseError{code: :BUSY}})

    assert render_async(view) =~ "Activated by Gateway"
    assert has_element?(view, "#license-results", "Unavailable")
    assert has_element?(view, "#gateway-license-list tbody tr", "Current")
    assert has_element?(view, "#gateway-license-history", "Could not load the current license")
    assert has_element?(view, "#gateway-license-fetch:not([disabled])")
  end

  defp base_capabilities, do: ~w(health.v1 actions.v1 actions.execution-timeout.v1 licensing.v1)

  defp admin_conn(conn) do
    admin = super_admin_fixture(%{must_change_password: false})
    init_test_session(conn, %{user_id: admin.id})
  end

  defp reply(gateway, operation, result) do
    assert_receive {:gateway_license_request, ^gateway, call, %{operation: {^operation, _}}},
                   2_000

    ExtensionGateway.reply_to_license(gateway, call, {operation, result})
  end

  defp summary(state, effective) do
    %LicenseSummary{
      license_id: Ecto.UUID.generate(),
      state: state,
      not_before: 1_800_000_000,
      expires_at: 1_803_000_000,
      effective: effective
    }
  end
end
