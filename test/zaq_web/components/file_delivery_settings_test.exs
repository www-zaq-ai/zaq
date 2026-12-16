defmodule ZaqWeb.Components.FileDeliverySettingsTest do
  use ZaqWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.FileDeliverySettings

  test "partial widget drafts retain omitted file fields without copying unrelated inputs" do
    files = %{"max_attachment_mb" => "2", "send_on_file_failure" => "true"}
    form = %{params: %{"file_delivery" => files, "name" => "Existing"}}
    params = %{"file_delivery" => %{"max_attachment_mb" => "", "_unused_max_attachment_mb" => ""}}

    assert FileDeliverySettings.draft_params(params, ["file_delivery"], {:partial, form}) ==
             %{"file_delivery" => %{files | "max_attachment_mb" => ""}}
  end

  property "outages restore only omitted file fields and respect explicit clears" do
    check all(limit <- string(:alphanumeric), policy <- member_of(["true", "false"])) do
      files = %{"max_attachment_mb" => limit, "send_on_file_failure" => policy}
      draft = %{"settings" => %{"file_delivery" => files}, "name" => "Old"}
      assigns = %{capabilities_error: true, form: %{params: draft}}
      path = ["settings", "file_delivery"]
      params = %{"name" => "New"}

      restored = FileDeliverySettings.draft_params(params, path, assigns)
      assert restored == %{draft | "name" => "New"}

      clear = %{"settings" => %{"file_delivery" => %{"max_attachment_mb" => ""}}}

      assert get_in(FileDeliverySettings.draft_params(clear, path, assigns), path) ==
               %{files | "max_attachment_mb" => ""}

      malformed = %{"settings" => "invalid"}
      assert FileDeliverySettings.draft_params(malformed, path, assigns) == malformed

      assert FileDeliverySettings.draft_params(params, path, %{
               assigns
               | capabilities_error: false
             }) == params
    end
  end

  test "lost file support retains only explicit whole-map clearing until stored settings are removed" do
    for stored <- [
          %{"max_attachment_bytes" => 1_000_001, "send_on_file_failure" => false},
          %{"send_on_file_failure" => false}
        ],
        clear <- ["false", "true"] do
      html =
        render_settings(%{resolved: %{file: :unsupported}},
          stored_settings: stored,
          settings: %{},
          params: %{"clear_stored" => clear}
        )

      tree = LazyHTML.from_fragment(html)
      assert html =~ "Clear stored file settings"
      assert html =~ "no longer supports file delivery"
      assert Enum.count(LazyHTML.query(tree, "#file-settings-clear-stored")) == 1

      assert Enum.count(LazyHTML.query(tree, "#file-settings-clear-stored[checked]")) ==
               if(clear == "true", do: 1, else: 0)

      refute html =~ "send_on_file_failure"
      refute html =~ ~s(type="number")

      unavailable = render_settings(%{}, stored_settings: stored, unavailable: true)
      assert unavailable =~ "Retry capabilities"
      refute unavailable =~ "Clear stored file settings"
    end

    refute render_settings(%{resolved: %{file: :unsupported}}, []) =~ "Clear stored file settings"
  end

  test "policy and root errors use shared field messages without editable metadata" do
    html =
      render_settings(%{resolved: %{file: :native}},
        id: "files",
        errors: %{"send_on_file_failure" => "Invalid policy", "file_delivery" => "Invalid files"}
      )

    tree = LazyHTML.from_fragment(html)

    assert LazyHTML.query(tree, "#files-error.zaq-field-error")
           |> LazyHTML.text()
           |> String.trim() ==
             "Invalid files"

    assert LazyHTML.query(tree, ".zaq-field-error") |> LazyHTML.text() =~ "Invalid policy"
    refute html =~ "type=\"number\""
  end

  test "fixed Clear submits the stored value when unchecked and a later blank when checked" do
    snapshot = %{
      resolved: %{file: :native},
      file_delivery: %{limits: %{max_attachments_per_message: %{value: 2, configurable: false}}}
    }

    html =
      render_settings(snapshot,
        name: "connection[file_delivery]",
        stored_settings: %{"max_attachments_per_message" => 3},
        settings: %{"max_attachments_per_message" => ""}
      )

    tree = LazyHTML.from_fragment(html)

    inputs =
      LazyHTML.query(tree, "input[name='connection[file_delivery][max_attachments_per_message]']")

    assert LazyHTML.attribute(inputs, "type") == ["hidden", "checkbox"]
    assert LazyHTML.attribute(inputs, "value") == ["3", ""]

    assert LazyHTML.query(tree, "#file-settings-clear-max_attachments_per_message[checked]")
           |> Enum.count() == 1

    refute html =~ ~s(type="number")
  end

  test "removed optional declarations retain only clear controls for persisted overrides" do
    snapshot = %{resolved: %{file: :native}}

    for {key, input} <- [
          {"max_attachment_bytes_per_message", "max_attachment_total_mb"},
          {"max_upload_request_bytes", "max_upload_request_mb"}
        ],
        draft <- [%{key => 1_000_001}, %{}] do
      html =
        render_settings(snapshot,
          stored_settings: %{key => 1_000_001},
          settings: draft,
          params: if(draft == %{}, do: %{input => ""}, else: %{})
        )

      tree = LazyHTML.from_fragment(html)
      assert Enum.count(LazyHTML.query(tree, "#file-settings-clear-#{input}")) == 1
      refute html =~ ~s(type="number")

      assert LazyHTML.query(tree, "input[type=hidden][name$='[#{input}]']")
             |> LazyHTML.attribute("value") == ["1.000001"]

      if draft == %{} do
        assert Enum.count(LazyHTML.query(tree, "#file-settings-clear-#{input}[checked]")) == 1
      end

      refute render_settings(snapshot, []) =~ "file-settings-clear-#{input}"
    end
  end

  test "declared bounds and effective requirements drive all file controls" do
    definition = %{
      value: :unresolved,
      configurable: true,
      required: true,
      type: :integer,
      unit: :bytes,
      validation: %{greater_than: 10, less_than_or_equal_to: 1000}
    }

    snapshot = %{
      resolved: %{file: :native},
      file_delivery: %{limits: %{max_attachment_bytes: definition}}
    }

    html = render_settings(snapshot, id: "typed")

    assert html =~ ~s(min="0.000011")
    assert html =~ ~s(max="0.001")
    assert html =~ ~s(aria-required="true")
    assert html =~ "Required for file delivery"
    refute html =~ "Leave blank to use the transport limit"
    refute html =~ ~s( required=)

    for optional <- [
          put_in(snapshot, [:resolved, :file], :unsupported),
          put_in(snapshot, [:file_delivery, :limits, :max_attachment_bytes, :value], 500)
        ] do
      html = render_settings(optional, id: "optional")

      refute html =~ "Required for file delivery"
      assert html =~ "Optional override"
    end
  end

  test "capability states distinguish failure, unsupported and supported controls without metadata" do
    html = render_settings(nil, id: "failed", unavailable: true)

    assert html =~ "Capabilities unavailable"
    assert html =~ ~s(phx-click="open_capabilities")
    assert html =~ "Retry capabilities"
    refute html =~ ~s(type="number")
    refute html =~ "send_on_file_failure"

    assert render_settings(%{}, id: "empty") == ""

    html = render_settings(%{resolved: %{file: :native}}, id: "embedded-files", heading: false)

    refute html =~ "<h3"
    assert html =~ "Send message if files fail"
  end

  test "form params strip only known LiveView usage markers without creating omitted file settings" do
    files = %{
      "_unused_max_attachment_mb" => "",
      "max_attachment_mb" => "1.000001",
      "_unused_send_on_file_failure" => "",
      "send_on_file_failure" => "false"
    }

    for path <- [["settings", "file_delivery"], ["file_delivery"]] do
      params = Enum.reduce(Enum.reverse(path), files, fn key, value -> %{key => value} end)
      cleaned = FileDeliverySettings.form_params(params, path)

      assert get_in(cleaned, path) == %{
               "max_attachment_mb" => "1.000001",
               "send_on_file_failure" => "false"
             }

      assert FileDeliverySettings.form_params(%{"name" => "Draft"}, path) == %{"name" => "Draft"}
      malformed = put_in(params, path, "malformed")
      assert FileDeliverySettings.form_params(malformed, path) == malformed
      unknown = put_in(params, path, %{"unexpected" => "true"})
      assert FileDeliverySettings.form_params(unknown, path) == unknown
    end
  end

  test "channel and SMTP forms share fixed, configurable, required and unresolved presentations" do
    snapshot = %{
      resolved: %{file: :fallback},
      file_delivery: %{
        limits: %{
          max_attachment_bytes: %{value: 5_000_000, configurable: false, required: false},
          max_attachment_bytes_per_message: %{
            value: 20_000_000,
            configurable: true,
            required: false
          },
          max_upload_request_bytes: %{value: 8_000_000, configurable: false, required: false},
          max_encoded_message_bytes: %{value: :unresolved, configurable: true, required: true},
          max_attachments_per_message: %{value: 10, configurable: true, required: false}
        }
      }
    }

    for name <- ["form[settings][file_delivery]", "email_config[file_delivery]"] do
      html =
        render_settings(snapshot,
          name: name,
          settings: %{"max_encoded_message_bytes" => 1_000_001},
          errors: %{"max_encoded_message_mb" => "Enter a positive size"}
        )

      assert html =~ "File delivery"
      assert html =~ "5 MB"
      assert html =~ "8 MB"
      assert html =~ "Fixed transport limit"
      assert html =~ "Enter a positive size"
      refute html =~ "Required for file delivery"
      refute html =~ "body, headers and encoded attachments"
      tree = LazyHTML.from_fragment(html)

      assert Enum.count(
               LazyHTML.query(
                 tree,
                 "#file-settings-max_encoded_message_mb.zaq-border-danger[aria-invalid=true][aria-describedby=file-settings-max_encoded_message_mb-error]"
               )
             ) == 1

      assert Enum.count(
               LazyHTML.query(tree, "#file-settings-max_encoded_message_mb-error.zaq-field-error")
             ) == 1

      valid_html = render_settings(snapshot, name: name)

      assert valid_html =~ "Required for file delivery"
      assert valid_html =~ "body, headers and encoded attachments"
      assert html =~ "1.000001"
      assert html =~ name <> "[max_encoded_message_mb]"
      assert html =~ name <> "[max_attachment_total_mb]"
      refute html =~ name <> "[max_attachment_mb]"
    end
  end

  test "unavailable and unsupported capabilities do not produce editable limits" do
    for snapshot <- [
          nil,
          %{},
          %{resolved: %{file: :unsupported}},
          %{
            kind: :data_source,
            resolved: %{file: :native},
            file_delivery: %{
              limits: %{max_attachment_bytes: %{value: 1000, configurable: true}}
            }
          }
        ] do
      html = render_settings(snapshot, id: "files")

      refute html =~ "File delivery"
      refute html =~ "type=\"number\""
    end

    for support <- [:native, :fallback] do
      html = render_settings(%{resolved: %{file: support}}, id: "files")

      assert html =~ "Unresolved"
      assert html =~ "Send message if files fail"
      refute html =~ "type=\"number\""
    end
  end

  defp render_settings(snapshot, opts) do
    render_component(
      &FileDeliverySettings.section/1,
      Keyword.merge([id: "file-settings", name: "files", snapshot: snapshot], opts)
    )
  end
end
