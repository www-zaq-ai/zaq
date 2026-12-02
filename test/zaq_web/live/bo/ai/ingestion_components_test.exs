defmodule ZaqWeb.Live.BO.AI.IngestionComponentsTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.IngestionFileGridView
  alias ZaqWeb.Components.DesignSystem.IngestionFileListView
  alias ZaqWeb.Components.DesignSystem.IngestionFileStatus
  alias ZaqWeb.Live.BO.AI.IngestionComponents

  # Matches ZaqWeb.Live.BO.AI.IngestionComponents.file_icon/1 image branch (unique SVG gradient ids).
  defp image_file_gradient_id(name), do: "img-gradient-#{:erlang.phash2(name)}"

  # ---------------------------------------------------------------------------
  # file_icon/1 — one test per extension branch
  # ---------------------------------------------------------------------------

  describe "file_icon/1" do
    test "renders PDF icon for .pdf files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "report.pdf")

      assert html =~ "PDF"
      assert html =~ "#DC2626"
    end

    test "renders PPTX icon for .pptx files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "slides.pptx")

      assert html =~ "#FF8A65"
      assert html =~ "#E64A19"
    end

    test "renders DOCX icon for .docx files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "document.docx")

      assert html =~ "DOCX"
      assert html =~ "#2563EB"
    end

    test "renders XLSX icon for .xlsx files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "spreadsheet.xlsx")

      assert html =~ "XLSX"
      assert html =~ "#16A34A"
    end

    test "renders XLSX icon for .xls files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "spreadsheet.xls")

      assert html =~ "XLSX"
      assert html =~ "#16A34A"
    end

    test "renders image icon for .png files" do
      name = "photo.png"
      html = render_component(&IngestionComponents.file_icon/1, name: name)
      id = image_file_gradient_id(name)

      assert html =~ id
      assert html =~ "url(##{id})"
    end

    test "renders image icon for .jpg files" do
      name = "photo.jpg"
      html = render_component(&IngestionComponents.file_icon/1, name: name)
      id = image_file_gradient_id(name)

      assert html =~ id
      assert html =~ "url(##{id})"
    end

    test "renders image icon for .jpeg files" do
      name = "photo.jpeg"
      html = render_component(&IngestionComponents.file_icon/1, name: name)
      id = image_file_gradient_id(name)

      assert html =~ id
      assert html =~ "url(##{id})"
    end

    test "renders CSV icon for .csv files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "data.csv")

      assert html =~ "CSV"
      assert html =~ "#059669"
    end

    test "renders MD icon for .md files" do
      html = render_component(&IngestionComponents.file_icon/1, name: "notes.md")

      assert html =~ "MD"
      assert html =~ "#0891B2"
    end

    test "renders generic document icon for unknown extensions" do
      html = render_component(&IngestionComponents.file_icon/1, name: "archive.zip")

      assert html =~ "currentColor"
      refute html =~ "PDF"
      refute html =~ "DOCX"
    end

    test "applies custom class attribute" do
      html = render_component(&IngestionComponents.file_icon/1, name: "doc.pdf", class: "w-8 h-8")

      assert html =~ ~s(class="w-8 h-8")
    end
  end

  # ---------------------------------------------------------------------------
  # status_pill_classes/1
  # ---------------------------------------------------------------------------

  describe "status_pill_classes/1" do
    test "returns correct semantic modifier for each status" do
      assert "zaq-pill" in IngestionComponents.status_pill_classes("pending")
      assert "zaq-pill--elevated" in IngestionComponents.status_pill_classes("pending")
      assert "zaq-pill--accent" in IngestionComponents.status_pill_classes("processing")
      assert "zaq-pill--success" in IngestionComponents.status_pill_classes("completed")

      assert "zaq-pill--warning" in IngestionComponents.status_pill_classes(
               "completed_with_errors"
             )

      assert "zaq-pill--danger" in IngestionComponents.status_pill_classes("failed")
      assert "zaq-pill--elevated" in IngestionComponents.status_pill_classes("unknown")
    end
  end

  describe "delegated helpers" do
    test "file_icon_color/1 returns semantic classes by extension" do
      assert IngestionComponents.file_icon_color("report.pdf") == "text-red-400"
      assert IngestionComponents.file_icon_color("notes.md") == "zaq-text-accent"
      assert IngestionComponents.file_icon_color("archive.zip") == "text-black/30"
    end

    test "folder_count_pill_classes/1 returns success and warning variants" do
      assert "zaq-pill--success" in IngestionComponents.folder_count_pill_classes(true)
      assert "zaq-pill--warning" in IngestionComponents.folder_count_pill_classes(false)
    end

    test "renders embedding configuration warning banner" do
      html = render_component(&IngestionComponents.ingestion_embedding_banner/1, %{})

      assert html =~ "embedding-warning-title"
      assert html =~ "Embedding not configured"
      assert html =~ "/bo/system-config?tab=embedding"
    end
  end

  describe "modal_share/1" do
    test "single sharing retains four permission chips and bulk extends the same row with action labels" do
      entry = %{name: "Alice", type: :person, id: 1, access_rights: ["read"]}

      common = [
        modal_name: "Selected files",
        share_modal_permissions: [],
        share_modal_targets_options: [],
        share_modal_pending: [entry]
      ]

      single =
        render_component(&IngestionComponents.modal_share/1, common) |> LazyHTML.from_document()

      assert Enum.count(LazyHTML.query(single, "input[phx-click=toggle_permission_right]")) == 4

      assert Enum.count(
               LazyHTML.query(single, "input[phx-click=toggle_permission_right][checked]")
             ) == 1

      access = %{
        state: :restricted,
        total: 2,
        public_count: 0,
        direct_count: 0,
        inherited_count: 0,
        unknown_count: 0,
        sharing: []
      }

      bulk =
        render_component(
          &IngestionComponents.modal_share/1,
          Keyword.merge(common,
            share_modal_bulk: true,
            share_modal_bulk_access: access,
            share_modal_expanded_target: "person:1"
          )
        )
        |> LazyHTML.from_document()

      assert Enum.count(LazyHTML.query(bulk, "form[phx-change=set_bulk_permission_right]")) == 4
      assert Enum.empty?(LazyHTML.query(bulk, "#bulk-permission-editor-0 select"))

      assert bulk |> LazyHTML.query("#bulk-right-0-read") |> LazyHTML.attribute("data-mode") == [
               "add"
             ]

      assert bulk
             |> LazyHTML.query("#bulk-right-0-write input[name=value]")
             |> LazyHTML.attribute("value") == [
               "keep"
             ]

      assert bulk |> LazyHTML.query("#bulk-right-0-read") |> LazyHTML.text() =~ "+ Add"

      assert bulk
             |> LazyHTML.query("#bulk-right-0-write [data-select-value=keep]")
             |> LazyHTML.text() =~ "Keep existing"
    end

    test "read-only sharing can search imported grants without exposing editing controls" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "Imported file",
          share_modal_read_only: true,
          share_modal_search: "ALICE",
          share_modal_permissions: [
            %{
              id: 1,
              person: %{full_name: "Alice", email: "alice@example.com"},
              team: nil,
              access_rights: ["read"]
            },
            %{
              id: 2,
              person: %{full_name: "Bob", email: "bob@example.com"},
              team: nil,
              access_rights: ["write"]
            }
          ],
          share_modal_targets_options: [],
          share_modal_pending: []
        )
        |> LazyHTML.from_document()

      assert Enum.count(LazyHTML.query(html, "#share-permission-search")) == 1
      assert html |> LazyHTML.query("#current-share-permissions") |> LazyHTML.text() =~ "Alice"
      refute html |> LazyHTML.query("#current-share-permissions") |> LazyHTML.text() =~ "Bob"

      assert Enum.empty?(
               LazyHTML.query(
                 html,
                 "[phx-click=confirm_share], [phx-click=remove_permission], #share-target-select"
               )
             )
    end

    for count <- [1, 5, 6] do
      test "shows all #{count} bulk file names with their file-type icons" do
        count = unquote(count)

        files =
          for index <- 1..count,
              do: %{name: "file-#{index}.pdf", path: "docs/file-#{index}.pdf", icon: nil}

        html =
          render_component(&IngestionComponents.modal_share/1,
            modal_name: "Selected files",
            share_modal_bulk: true,
            share_modal_files: files,
            share_modal_permissions: [],
            share_modal_targets_options: [],
            share_modal_pending: []
          )
          |> LazyHTML.from_document()

        assert Enum.count(LazyHTML.query(html, "#bulk-permission-files li")) == count

        assert html
               |> LazyHTML.query("#bulk-permission-files li span[title]")
               |> Enum.map(&LazyHTML.text/1) == Enum.map(files, & &1.name)

        assert html
               |> LazyHTML.query("#bulk-permission-files svg text")
               |> Enum.map(&(LazyHTML.text(&1) |> String.trim())) == List.duplicate("PDF", count)

        assert html |> LazyHTML.query("#bulk-permission-files") |> LazyHTML.attribute("tabindex") ==
                 if(count > 5, do: ["0"], else: [])
      end
    end

    test "uses the provider file icon when available" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "Selected files",
          share_modal_bulk: true,
          share_modal_files: [
            %{name: "budget.pdf", path: "budget.pdf", icon: "/provider/pdf.svg"}
          ],
          share_modal_permissions: [],
          share_modal_targets_options: [],
          share_modal_pending: []
        )
        |> LazyHTML.from_document()

      assert html |> LazyHTML.query("#bulk-permission-files img") |> LazyHTML.attribute("src") ==
               ["/provider/pdf.svg"]

      assert Enum.empty?(LazyHTML.query(html, "#bulk-permission-files svg"))
    end

    test "single-item sharing does not render the bulk file list" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "single.pdf",
          share_modal_files: [%{name: "single.pdf", path: "single.pdf", icon: nil}],
          share_modal_permissions: [],
          share_modal_targets_options: [],
          share_modal_pending: []
        )

      refute html =~ "bulk-permission-files"
    end

    test "bulk mode labels additions and never offers removal of existing grants" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "2 selected files",
          share_modal_bulk: true,
          share_modal_permissions: [
            %{
              id: 1,
              person: %{full_name: "Alice", email: "alice@example.com"},
              team: nil,
              access_rights: ["write"]
            }
          ],
          share_modal_targets_options: [],
          share_modal_pending: [%{name: "Team", access_rights: ["read"]}]
        )

      assert html =~ "Add Permissions"
      assert html =~ "Add public access to every selected file"
      refute html =~ ~s(phx-click="remove_permission")
      refute html =~ ~s(disabled="disabled")
    end

    test "enables Save when an existing direct permission was removed" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "shared.md",
          share_modal_permissions: [],
          share_modal_targets_options: [],
          share_modal_pending: [],
          share_modal_removed?: true
        )

      refute html =~ ~s(disabled="disabled")
    end

    test "shows inherited public access as enabled but non-editable" do
      html =
        render_component(&IngestionComponents.modal_share/1,
          modal_name: "child.md",
          share_modal_permissions: [],
          share_modal_targets_options: [],
          share_modal_pending: [],
          share_modal_public_inherited?: true
        )

      assert html =~ ~s(aria-checked="true")
      assert html =~ "inherited"
      assert html =~ " disabled"
    end
  end

  test "bulk Permissions action uses the table share icon" do
    html =
      render_component(&IngestionComponents.file_browser_header/1,
        selected: MapSet.new(["report.pdf"]),
        selected_file_count: 1,
        action_capabilities: %{share: true},
        ingest_mode: "async"
      )
      |> LazyHTML.from_document()

    assert Enum.count(LazyHTML.query(html, "#bulk-permissions-button .hero-share")) == 1
  end

  describe "ingestion file status helpers" do
    test "file_ingestion_status applies defaults around partial map entries" do
      status =
        IngestionFileStatus.file_ingestion_status(%{"notes.md" => %{stale?: true}}, "notes.md")

      assert status.stale?
      assert status.ingested_at == nil
      assert status.job_status == nil
      assert status.permissions_count == 0
      refute status.is_public
      refute status.can_share?
    end

    test "renders read-only shared badge as permission button" do
      html =
        render_component(&IngestionFileStatus.shared_badge/1,
          permissions_count: 7,
          path: "provider-file-1"
        )

      assert html =~ ~s(<button)
      assert html =~ ~s(type="button")
      assert html =~ ~s(phx-click="view_provider_permissions")
      assert html =~ ~s(phx-value-path="provider-file-1")
      assert html =~ "Permissions are managed in the data source"
      assert html =~ "shared"
      refute html =~ "Shared with 7 person(s)/team(s)"
    end

    test "renders editable shared badge as share button with permissions title" do
      html =
        render_component(&IngestionFileStatus.shared_badge/1,
          share_editable: true,
          permissions_count: 3,
          path: "source-file.md"
        )

      assert html =~ ~s(<button)
      assert html =~ "zaq-pill zaq-pill--shared zaq-text-caption"
      assert html =~ ~s(phx-click="share_item")
      assert html =~ ~s(phx-value-path="source-file.md")
      assert html =~ ~s[title="Shared with 3 person(s)/team(s)"]
      assert html =~ "shared"
      refute html =~ ~s(phx-click="view_provider_permissions")
      refute html =~ "Permissions are managed in the data source"
    end

    test "record helpers support fallback shapes" do
      assert IngestionFileStatus.record_path(%{name: "fallback.md"}) == "fallback.md"
      assert IngestionFileStatus.record_file?(%{kind: :file})
      assert IngestionFileStatus.record_folder?(%{kind: "folder"})
      assert IngestionFileStatus.record_folder?(%{type: :directory})
    end
  end

  describe "list view rendering" do
    test "list badge opens details while grid keeps its compact progress" do
      entry = %{
        name: "report.md",
        path: "report.md",
        kind: :file,
        size: 64,
        modified_at: ~U[2026-06-23 06:00:00Z]
      }

      summary = %{
        "total_chunks_detected" => 4,
        "total_chunks_indexed" => 3,
        "total_chunks_simple_indexed" => 1,
        "detected_languages" => ["english", "hindi"],
        "errors" => []
      }

      for {component, list?} <- [
            {&IngestionFileListView.file_list_view/1, true},
            {&IngestionFileGridView.file_grid_view/1, false}
          ] do
        html =
          render_component(component,
            entries: [entry],
            selected: MapSet.new(),
            current_dir: ".",
            ingestion_map: %{
              "report.md" => %{
                ingested_at: ~U[2026-06-23 06:00:00Z],
                ingestion_summary: summary
              }
            }
          )

        if list? do
          assert html =~ ~s(phx-click="open_ingestion_details")
          assert html =~ "View ingestion details for report.md"
          refute html =~ "zaq-ingestion-progress__specific"
          refute html =~ "English"
        else
          assert html =~ "zaq-ingestion-progress__specific"
          assert html =~ "zaq-ingestion-progress__simple"
          assert html =~ "English"
          assert html =~ "Hindi"
          assert html =~ "2 language-specific"
          assert html =~ "1 language-neutral indexing"
        end
      end
    end

    test "shows move action when move is supported" do
      html =
        render_component(&IngestionFileListView.file_list_view/1,
          entries: [
            %{
              name: "alpha.md",
              path: "alpha.md",
              kind: :file,
              size: 10,
              modified_at: ~U[2026-01-01 00:00:00Z]
            }
          ],
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{},
          action_capabilities: %{move: true, update: true}
        )

      assert html =~ ~s(phx-click="move_item")
      assert html =~ ~s(title="Move to…")
    end

    test "applies selected row variant when entry is in selected set" do
      html =
        render_component(&IngestionFileListView.file_list_view/1,
          entries: [
            %{name: "alpha.md", type: :file, size: 10, modified_at: ~U[2026-01-01 00:00:00Z]}
          ],
          selected: MapSet.new(["alpha.md"]),
          current_dir: ".",
          ingestion_map: %{}
        )

      assert html =~ "zaq-table-row--selected"
    end

    test "renders processing, pending, and failed ingestion statuses" do
      entries =
        for name <- ["processing.md", "pending.md", "failed.md"] do
          %{
            name: name,
            path: name,
            kind: :file,
            size: 1024,
            modified_at: ~U[2026-01-01 00:00:00Z]
          }
        end

      html =
        render_component(&IngestionFileListView.file_list_view/1,
          entries: entries,
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{
            "processing.md" => %{job_status: "processing"},
            "pending.md" => %{job_status: "pending"},
            "failed.md" => %{job_status: "failed"}
          }
        )

      assert html =~ "processing"
      assert html =~ "zaq-pill--accent"
      assert html =~ "zaq-pill--pulse"
      assert html =~ "pending"
      assert html =~ "zaq-pill--elevated"
      assert html =~ "failed"
      assert html =~ "zaq-pill--danger"

      assert length(Regex.scan(~r/zaq-pill--pulse/, html)) == 1
    end

    test "renders complete and partial folder ingestion progress" do
      html =
        render_component(&IngestionFileListView.file_list_view/1,
          entries: [
            %{
              name: "complete",
              path: "complete",
              kind: :folder,
              size: 0,
              modified_at: ~U[2026-01-01 00:00:00Z]
            },
            %{
              name: "partial",
              path: "partial",
              kind: :folder,
              size: 0,
              modified_at: ~U[2026-01-01 00:00:00Z]
            }
          ],
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{
            "complete" => %{total_size: 2048, file_count: 3, ingested_count: 3},
            "partial" => %{total_size: 4096, file_count: 5, ingested_count: 2}
          }
        )

      assert html =~ "3/3"
      assert html =~ "2/5"
      assert html =~ "var(--zaq-text-color-body-success)"
      assert html =~ "var(--zaq-text-color-body-warning)"
      assert html =~ "2.0 KB"
      assert html =~ "4.0 KB"
    end
  end

  describe "grid view rendering" do
    test "renders empty directory state" do
      html =
        render_component(&IngestionFileGridView.file_grid_view/1,
          entries: [],
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{}
        )

      assert html =~ "Empty directory"
    end

    test "renders folder stats with completed count and fallback dash for empty folder size" do
      html =
        render_component(&IngestionFileGridView.file_grid_view/1,
          entries: [
            %{name: "docs", kind: "folder", path: "docs"},
            %{name: "empty", type: :directory, path: "empty"}
          ],
          selected: MapSet.new(["docs"]),
          current_dir: ".",
          ingestion_map: %{
            "docs" => %{total_size: 2048, file_count: 3, ingested_count: 3},
            "empty" => %{total_size: 0, file_count: 0, ingested_count: 0}
          }
        )

      assert html =~ "2.0 KB"
      assert html =~ "3/3"
      assert html =~ <<0xE2, 0x80, 0x94>>
      assert html =~ "zaq-ingestion-file-grid-card--selected"
    end

    test "renders ingested public and shared indicators" do
      html =
        render_component(&IngestionFileGridView.file_grid_view/1,
          entries: [
            %{
              name: "report.pdf",
              path: "report.pdf",
              kind: :file,
              size: 4096
            }
          ],
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{
            "report.pdf" => %{
              ingested_at: ~U[2026-06-23 06:00:00Z],
              stale?: false,
              permissions_count: 2,
              is_public: true,
              can_share?: true
            }
          }
        )

      assert html =~ "ingested"
      assert html =~ "shared"
      assert html =~ "public"
      refute html =~ "report.md"
      refute html =~ "report.md"
    end

    test "renders shared and public indicators without ingested status" do
      html =
        render_component(&IngestionFileGridView.file_grid_view/1,
          entries: [%{name: "draft.md", kind: :file, size: 10}],
          selected: MapSet.new(),
          current_dir: ".",
          ingestion_map: %{
            "draft.md" => %{permissions_count: 1, is_public: true, can_share?: false}
          }
        )

      assert html =~ "shared"
      assert html =~ "public"
      refute html =~ "ingested"
      refute html =~ ~s(title="Share with roles")
    end
  end

  # ---------------------------------------------------------------------------
  # upload_section/1 — folder_drop_skipped rendering
  # ---------------------------------------------------------------------------

  describe "upload_section/1 folder_drop_skipped" do
    defp build_uploads do
      # Minimal mock that satisfies the component's @uploads.files access
      %{
        files: %Phoenix.LiveView.UploadConfig{
          ref: "phx-upload-ref",
          entries: [],
          errors: [],
          name: :files,
          accept: :any,
          max_entries: 10,
          max_file_size: 20_000_000,
          chunk_size: 64_000,
          chunk_timeout: 10_000,
          external: false,
          auto_upload?: false,
          progress_event: nil
        }
      }
    end

    test "renders skipped section with 'unsupported format' for known reason" do
      html =
        render_component(&IngestionComponents.upload_section/1,
          uploads: build_uploads(),
          embedding_ready: true,
          folder_drop_skipped: [
            %{"name" => "x.json", "path" => "x.json", "reason" => "unsupported_format"}
          ]
        )

      assert html =~ "x.json"
      assert html =~ "unsupported format"
    end

    test "renders no skipped section when folder_drop_skipped is empty" do
      html =
        render_component(&IngestionComponents.upload_section/1,
          uploads: build_uploads(),
          embedding_ready: true,
          folder_drop_skipped: []
        )

      refute html =~ "Skipped"
      refute html =~ ~s/data-testid="skipped-files"/
    end

    test "renders catch-all 'skipped' text for unknown reason" do
      html =
        render_component(&IngestionComponents.upload_section/1,
          uploads: build_uploads(),
          embedding_ready: true,
          folder_drop_skipped: [
            %{"name" => "mystery.bin", "path" => "mystery.bin", "reason" => "some_weird_reason"}
          ]
        )

      assert html =~ "mystery.bin"
      assert html =~ "skipped"
      refute html =~ "unsupported format"
    end

    test "upload button still renders when folder_drop_skipped is non-empty (regression guard)" do
      # Build uploads with one entry to trigger the upload button
      entry = %Phoenix.LiveView.UploadEntry{
        ref: "phx-ref-1",
        uuid: "uuid-1",
        upload_ref: "phx-upload-ref",
        upload_config: :files,
        client_name: "test.md",
        client_size: 100,
        client_type: "text/markdown",
        client_relative_path: nil,
        done?: false,
        cancelled?: false,
        preflighted?: false,
        progress: 0,
        valid?: true
      }

      uploads = %{
        files: %Phoenix.LiveView.UploadConfig{
          ref: "phx-upload-ref",
          entries: [entry],
          errors: [],
          name: :files,
          accept: :any,
          max_entries: 10,
          max_file_size: 20_000_000,
          chunk_size: 64_000,
          chunk_timeout: 10_000,
          external: false,
          auto_upload?: false,
          progress_event: nil
        }
      }

      html =
        render_component(&IngestionComponents.upload_section/1,
          uploads: uploads,
          embedding_ready: true,
          folder_drop_skipped: [
            %{"name" => "x.json", "path" => "x.json", "reason" => "unsupported_format"}
          ]
        )

      assert html =~ "upload-files-button"
      assert html =~ "x.json"
    end
  end

  # ---------------------------------------------------------------------------
  # skip_reason/1
  # ---------------------------------------------------------------------------

  describe "skip_reason/1" do
    test "returns 'unsupported format' for unsupported_format" do
      assert IngestionComponents.skip_reason("unsupported_format") == "unsupported format"
    end

    test "catch-all returns 'skipped' for unknown reasons" do
      assert IngestionComponents.skip_reason(~s/some_unknown_reason/) == ~s/skipped/
      assert IngestionComponents.skip_reason(~s/another_weird_thing/) == ~s/skipped/
    end
  end
end
