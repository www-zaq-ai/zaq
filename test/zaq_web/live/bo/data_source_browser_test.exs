defmodule ZaqWeb.Live.BO.DataSourceBrowserTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ZaqWeb.Live.BO.DataSourceBrowser

  test "labels selected folders consistently for all BO datasource pickers" do
    assert DataSourceBrowser.folder_label(%{folder_path: "Evidence", folder_id: "opaque"}) ==
             "Evidence"

    assert DataSourceBrowser.folder_label(%{folder_path: nil, folder_id: "root"}) == "root"

    assert DataSourceBrowser.folder_label(%{folder_path: nil, folder_id: nil}) ==
             "No folder selected"
  end

  describe "source/2" do
    property "preserves explicit filters, including empty maps, regardless of scope identity" do
      check all(
              scope_id <- string(:alphanumeric, min_length: 1, max_length: 20),
              filters <-
                map_of(string(:alphanumeric, min_length: 1), string(:alphanumeric), max_length: 4),
              key <- member_of([:filters, "filters"])
            ) do
        config = %{id: 12, provider: "google_drive"}
        source = DataSourceBrowser.source(config, %{key => filters, :scope_id => scope_id})

        assert source.filters == filters
        assert DataSourceBrowser.source(config, source) == source
        assert DataSourceBrowser.list_params(source, nil)["filters"] == filters
      end
    end

    test "empty filters do not turn a config id into a provider folder id" do
      source = DataSourceBrowser.source(%{id: 12, provider: "google_drive"}, %{filters: %{}})

      assert source.filters == %{}
      assert DataSourceBrowser.current_folder(source, []).id == nil

      assert DataSourceBrowser.destination_params(source, []) == %{
               config_id: "12",
               parent_id: nil,
               path: nil
             }
    end

    test "normalizes atom and string scope keys into a stable source" do
      config = %{id: 12, name: "Documents", provider: "disk"}

      source =
        DataSourceBrowser.source(config, %{
          "provider" => :disk,
          "config_id" => 34,
          scope_id: :volume_a,
          filters: %{"parent" => "volume-a"},
          label: "Volume A"
        })

      assert source.id == "disk:34:volume_a"
      assert source.provider == "disk"
      assert source.config_id == 34
      assert source.scope_id == "volume_a"
      assert source.filters == %{"parent" => "volume-a"}
      assert source.label == "Volume A"
    end

    test "uses provider and scope defaults when labels and names are absent" do
      config = %{id: 12, provider: "google_drive"}

      assert DataSourceBrowser.source(config, %{"scope_id" => "root"}) == %{
               id: "google_drive:12:root",
               provider: "google_drive",
               config_id: 12,
               scope_id: "root",
               filters: %{"parent" => "root"},
               label: "Google Drive",
               path: nil
             }
    end
  end

  describe "navigation" do
    test "enters existing folders and ignores forged ids" do
      entries = [%{id: "a", name: "A", path: "a"}]

      assert DataSourceBrowser.enter_folder([], entries, "a") == entries
      assert DataSourceBrowser.enter_folder([], entries, "missing") == []
    end

    test "current folder falls back to source parent root" do
      source = %{filters: %{"parent" => "volume-a"}}

      assert DataSourceBrowser.current_folder(source, []).id == "volume-a"
      assert DataSourceBrowser.current_folder(source, [%{id: "child"}]).id == "child"
    end

    property "up_stack removes exactly the final folder" do
      folder =
        gen all(
              id <- string(:alphanumeric, min_length: 1, max_length: 12),
              name <- string(:alphanumeric, min_length: 1, max_length: 12),
              path <- string(:alphanumeric, min_length: 1, max_length: 12)
            ) do
          %{id: id, name: name, path: path}
        end

      check all(
              prefix <- list_of(folder, max_length: 8),
              final_folder <- folder
            ) do
        assert DataSourceBrowser.up_stack(prefix ++ [final_folder]) == prefix
      end
    end

    test "up_stack returns an empty stack for an empty stack" do
      assert DataSourceBrowser.up_stack([]) == []
    end
  end

  describe "document_list_params/3" do
    property "preserves source filters at root and drops root overrides from child requests" do
      check all(
              {provider, scope_id, child_path} <-
                member_of([
                  {"disk", "archives", "archives/Reports"},
                  {"google_drive", "7", "reports-folder-id"}
                ]),
              mode <- member_of([:browse, :move_picker]),
              parent_key <- member_of(["parent", :parent]),
              shared_key <- member_of(["include_shared", :include_shared]),
              include_shared <- boolean(),
              name <- string(:alphanumeric, min_length: 1, max_length: 24)
            ) do
        child_filters = %{"name" => name}

        root_filters =
          Map.merge(child_filters, %{parent_key => "selected-root", shared_key => include_shared})

        source = %{provider: provider, config_id: 7, scope_id: scope_id, filters: root_filters}

        root_params = %{
          provider: provider,
          config_id: 7,
          scope_id: scope_id,
          path: "/",
          filters: root_filters,
          include_permissions: mode == :browse
        }

        assert DataSourceBrowser.document_list_params(source, "/", mode) == root_params

        assert DataSourceBrowser.document_list_params(source, child_path, mode) == %{
                 root_params
                 | path: child_path,
                   filters: child_filters
               }
      end
    end

    test "preserves the SharePoint parent filter contract" do
      source = %{provider: "sharepoint", config_id: 7, scope_id: "7", filters: %{}}

      assert DataSourceBrowser.document_list_params(source, "/", :browse).filters == %{}

      assert DataSourceBrowser.document_list_params(source, "/", :move_picker).filters == %{
               "parent" => nil
             }

      for mode <- [:browse, :move_picker] do
        assert DataSourceBrowser.document_list_params(source, "folder-id", mode).filters == %{
                 "parent" => "folder-id",
                 "include_shared" => false
               }
      end
    end
  end

  describe "provider parameters" do
    test "builds list filters from source root and current parent" do
      source = %{config_id: 1, filters: %{"parent" => "volume-a"}}

      assert DataSourceBrowser.list_params(source, nil) == %{
               "config_id" => 1,
               "filters" => %{"parent" => "volume-a"},
               "include_permissions" => false
             }

      assert get_in(DataSourceBrowser.list_params(source, "child"), ["filters", "parent"]) ==
               "child"

      assert DataSourceBrowser.list_params(source, "child")["filters"] == %{
               "parent" => "child",
               "include_shared" => false
             }

      assert DataSourceBrowser.list_params(source, "volume-a")["filters"] == source.filters

      assert DataSourceBrowser.list_params(source, "", true) == %{
               "config_id" => 1,
               "filters" => %{"parent" => "volume-a"},
               "include_permissions" => true
             }
    end

    test "builds destination params from an opaque folder id and path" do
      source = %{config_id: 7, filters: %{}}
      stack = [%{id: "opaque-folder-id", path: "Reports"}]

      assert DataSourceBrowser.destination_params(source, stack) == %{
               config_id: "7",
               parent_id: "opaque-folder-id",
               path: "Reports"
             }
    end

    test "uses the canonical record id when navigation is keyed by a display path" do
      source = %{config_id: 7, filters: %{"parent" => "docs"}}
      stack = [%{id: "Reports", record_id: "opaque-folder-id", path: "Reports"}]

      assert DataSourceBrowser.destination_params(source, stack) == %{
               config_id: "7",
               parent_id: "opaque-folder-id",
               path: "docs/Reports"
             }
    end

    test "builds CreateDocument folder params under selected source root" do
      source = %{provider: "disk", config_id: 7, filters: %{"parent" => "volume-a"}}

      assert DataSourceBrowser.create_folder_params(source, [], "New") == %{
               name: "New",
               kind: "folder",
               provider: "disk",
               config_id: "7",
               parent_id: "volume-a",
               path: "volume-a"
             }

      assert DataSourceBrowser.create_folder_params(
               source,
               [%{id: "opaque-folder-id", path: "Reports"}],
               "New"
             ) == %{
               name: "New",
               kind: "folder",
               provider: "disk",
               config_id: "7",
               parent_id: "opaque-folder-id",
               path: "volume-a/Reports"
             }
    end
  end
end
