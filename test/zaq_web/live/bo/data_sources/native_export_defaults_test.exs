defmodule ZaqWeb.Live.BO.DataSources.NativeExportDefaultsTest do
  use ZaqWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Engine.ChannelConfig
  alias Zaq.Repo
  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs

  @document "application/vnd.google-apps.document"
  @spreadsheet "application/vnd.google-apps.spreadsheet"
  @drawing "application/vnd.google-apps.drawing"
  @presentation "application/vnd.google-apps.presentation"
  @xlsx "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  @ods "application/vnd.oasis.opendocument.spreadsheet"

  defmodule ExportOptionsBridge do
    def export_options(_config, _params) do
      {:ok,
       %{
         export_formats_by_native_type: %{
           "application/vnd.google-apps.document" => ["application/pdf"],
           "application/vnd.google-apps.drawing" => ["application/x-custom-drawing"],
           "application/vnd.google-apps.presentation" => ["application/pdf"],
           "application/vnd.google-apps.spreadsheet" => [
             "text/csv",
             "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
           ]
         }
       }}
    end
  end

  setup %{conn: conn} do
    stub(Zaq.NodeRouterMock, :find_node, fn _ -> :channels@localhost end)
    user = admin_fixture(%{must_change_password: false})
    original_channels = Application.fetch_env!(:zaq, :channels)
    ProviderLiveDataSourceBridgeStubs.put_bridge(:google_drive, ExportOptionsBridge)
    on_exit(fn -> Application.put_env(:zaq, :channels, original_channels) end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Configured Drive",
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{
          "connect" => %{
            "export_defaults_by_native_mime" => %{@document => "", @spreadsheet => @ods}
          }
        }
      })
      |> Repo.insert!()

    %{conn: init_test_session(conn, %{user_id: user.id}), config: config}
  end

  test "new Drive connectors show readable labels and save supported defaults", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/bo/channels/data_source/google_drive")
    view |> element("#new-config-button") |> render_click()

    spreadsheet = export_select(@spreadsheet)

    for native_mime <- [@document, @presentation, @spreadsheet, @drawing] do
      assert has_element?(view, "#{export_select(native_mime)}[phx-no-unused-field]")
    end

    assert has_element?(
             view,
             ~s(#{spreadsheet} option[value="#{@xlsx}"][selected]),
             "Excel Workbook (.xlsx)"
           )

    assert has_element?(view, ~s(#{spreadsheet} option[value="text/csv"]), "CSV (.csv)")

    assert has_element?(
             view,
             ~s(#{export_select(@document)} option[value="application/pdf"][selected]),
             "PDF (.pdf)"
           )

    drawing = export_select(@drawing)
    assert has_element?(view, "#{drawing} option[disabled][selected]", "No built-in default")

    assert has_element?(
             view,
             ~s(#{drawing} option[value="application/x-custom-drawing"]),
             "application/x-custom-drawing"
           )

    refute has_element?(view, ~s(#{drawing} option[value="image/png"]))

    view |> form("#config-form", form: %{name: "New Drive"}) |> render_submit()

    config = Repo.get_by!(ChannelConfig, name: "New Drive", provider: "google_drive")

    assert %{
             @document => "application/pdf",
             @presentation => "application/pdf",
             @spreadsheet => @xlsx
           } ==
             get_in(config.settings, ["connect", "export_defaults_by_native_mime"])
  end

  test "editing Drive preserves explicit No default and a saved legacy format", %{
    conn: conn,
    config: config
  } do
    {:ok, view, _} = live(conn, "/bo/channels/data_source/google_drive")
    view |> element("#edit-config-#{config.id}") |> render_click()

    assert has_element?(
             view,
             ~s(#{export_select(@document)} option[value=""][selected]),
             "No default"
           )

    assert has_element?(
             view,
             ~s(#{export_select(@spreadsheet)} option[value="#{@ods}"][selected]),
             "OpenDocument Spreadsheet (.ods)"
           )

    assert has_element?(
             view,
             "#{export_select(@presentation)} option[disabled][selected]",
             "Default not set"
           )

    view |> form("#config-form", form: %{name: "Renamed Drive"}) |> render_submit()

    assert %{@document => "", @spreadsheet => @ods} ==
             get_in(Repo.get!(ChannelConfig, config.id).settings, [
               "connect",
               "export_defaults_by_native_mime"
             ])
  end

  defp export_select(native_mime) do
    ~s(select[name="form[settings][connect][export_defaults_by_native_mime][#{native_mime}]"])
  end
end
