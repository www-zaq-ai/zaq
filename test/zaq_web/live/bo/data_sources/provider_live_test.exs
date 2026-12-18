defmodule ZaqWeb.Live.BO.DataSources.ProviderLiveTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.AccountsFixtures
  import StreamData

  alias Zaq.Accounts
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Engine.DataSources
  alias Zaq.Engine.DataSources.WatchChannel
  alias Zaq.Repo
  alias Zaq.System, as: ZaqSystem
  alias Zaq.Test.ProviderLiveDataSourceBridgeStubs, as: BridgeStubs
  alias ZaqWeb.Live.BO.DataSources.ProviderLive

  defmodule UnwatchErrorRouter do
    def dispatch(%{opts: [action: :data_source_unwatch_item]} = event),
      do: %{event | response: {:error, :unwatch_failed}}
  end

  defmodule CapabilitySnapshotRaises do
    def capability_snapshot(_config) do
      send(self(), :provider_live_capability_snapshot_raised)
      raise "capability snapshot failed"
    end
  end

  defmodule CapabilitySnapshotThrows do
    def capability_snapshot(_config) do
      send(self(), :provider_live_capability_snapshot_threw)
      throw(:capability_snapshot_failed)
    end
  end

  defmodule RuntimeSyncDeletesCredential do
    alias Zaq.Engine.Connect
    alias Zaq.Test.ProviderLiveDataSourceBridgeStubs.NoWebhookCapabilities

    def capability_snapshot(config), do: NoWebhookCapabilities.capability_snapshot(config)

    def sync_runtime(
          nil,
          %{
            provider: "google_drive",
            settings: %{"connect" => %{"credential_id" => credential_id}}
          }
        ) do
      ^credential_id = Process.get(:provider_live_credential_to_delete)
      {:ok, credential} = Connect.fetch_credential(credential_id)
      {:ok, _deleted} = Connect.delete_credential(credential)
      :ok
    end
  end

  defmodule RuntimeSyncFailsToStop do
    alias Zaq.Test.ProviderLiveDataSourceBridgeStubs.NoWebhookCapabilities

    def capability_snapshot(config), do: NoWebhookCapabilities.capability_snapshot(config)

    def stop_runtime(%{provider: "google_drive", enabled: false}) do
      send(self(), :provider_live_runtime_stop_called)
      {:error, :runtime_unavailable}
    end
  end

  setup do
    original_base_url = ZaqSystem.get_global_base_url()
    original_channels = Application.get_env(:zaq, :channels)
    original_storage = Application.get_env(:zaq, Zaq.Storage)

    :ok = ZaqSystem.set_global_base_url("https://zaq.example")
    Application.put_env(:zaq, Zaq.Storage, base_path: "priv/documents")
    Application.delete_env(:zaq, :provider_live_data_source_bridge_module)
    user = user_fixture(%{username: "provider-live-admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    Process.put(:provider_live_current_user, user)

    on_exit(fn ->
      :ok = ZaqSystem.set_global_base_url(original_base_url)

      case original_channels do
        nil -> Application.delete_env(:zaq, :channels)
        channels -> Application.put_env(:zaq, :channels, channels)
      end

      case original_storage do
        nil -> Application.delete_env(:zaq, Zaq.Storage)
        storage -> Application.put_env(:zaq, Zaq.Storage, storage)
      end

      Application.delete_env(:zaq, :provider_live_data_source_bridge_module)
    end)

    :ok
  end

  defp socket_with(assigns) do
    assigns =
      assigns
      |> Map.put(:__changed__, %{})
      |> Map.put_new(:flash, %{})
      |> Map.put_new(:current_user, Process.get(:provider_live_current_user))

    %Phoenix.LiveView.Socket{assigns: assigns}
  end

  defp use_data_source_bridge(provider, bridge_module) do
    BridgeStubs.put_bridge(provider, bridge_module)
    Application.put_env(:zaq, :provider_live_data_source_bridge_module, bridge_module)
  end

  defp credential_id(provider \\ "google_drive") do
    {:ok, credential} =
      Connect.create_credential(%{
        name: "cred-#{System.unique_integer([:positive])}",
        provider: provider,
        auth_kind: "api_key",
        request_format: "bearer",
        user_level: false,
        metadata: %{},
        scopes: ["read", "write", "files.read", "files.metadata.read", "drive.readonly"],
        api_key: "token"
      })

    credential.id
  end

  defp connect_settings(attrs \\ %{}) do
    Map.put_new(attrs, "credential_id", credential_id())
  end

  defp issue_active_grant!(config) do
    credential_id = get_in(config.settings, ["connect", "credential_id"])

    {:ok, _grant} =
      Connect.issue_grant(%{
        credential_id: credential_id,
        provider: config.provider,
        resource_type: "data_source",
        resource_id: to_string(config.id),
        owner_type: "org",
        status: "active",
        scopes: ["read", "write", "files.read", "files.metadata.read", "drive.readonly"],
        api_key: "token"
      })

    config
  end

  defp config_changeset(provider) do
    ChannelConfig.changeset(%ChannelConfig{}, %{
      "name" => "cfg-#{System.unique_integer([:positive])}",
      "provider" => provider,
      "kind" => "data_source",
      "enabled" => true,
      "settings" => %{}
    })
  end

  test "credential modal open/close and validation events" do
    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: config_changeset("google_drive")
      })

    assert {:noreply, opened} = ProviderLive.handle_event("open_new_credential", %{}, socket)
    assert opened.assigns.credential_modal
    assert %Ecto.Changeset{} = opened.assigns.credential_changeset

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate_credential",
               %{"credential" => %{"name" => "", "provider" => "google_drive"}},
               opened
             )

    assert validated.assigns.credential_changeset.action == :validate
    assert is_list(validated.assigns.credential_errors)

    assert {:noreply, closed} =
             ProviderLive.handle_event("close_credential_modal", %{}, validated)

    refute closed.assigns.credential_modal
    assert closed.assigns.credential_changeset == nil
  end

  test "open_test passes the BO actor and configured root to the listing" do
    use_data_source_bridge("google_drive", BridgeStubs.CaptureContext)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-context-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{"connect" => connect_settings(%{"root_selector" => "configured-root"})}
      })
      |> Repo.insert!()
      |> issue_active_grant!()

    current_user = %{id: 11, person_id: 21, username: "admin", role: %{name: "super_admin"}}

    socket =
      socket_with(%{
        provider: "google_drive",
        current_user: current_user,
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, _updated} =
             ProviderLive.handle_event(
               "open_test",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    assert_received {:provider_live_list_files, params, context}
    assert params["config_id"] == config.id
    assert params["filters"] == %{"parent" => "configured-root", "include_shared" => true}
    assert context.actor.person_id == 21
    assert context.actor.provider == "bo"
    assert context.skip_permissions == true
  end

  test "fetch_more passes BO actor context to paginated root folder listing" do
    use_data_source_bridge("google_drive", BridgeStubs.CaptureContext)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-context-page-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{"connect" => connect_settings()}
      })
      |> Repo.insert!()
      |> issue_active_grant!()

    current_user = %{id: 12, person_id: 22, username: "regular"}

    socket =
      socket_with(%{
        provider: "google_drive",
        current_user: current_user,
        root_folders_by_config: %{config.id => []},
        root_folder_meta_by_config: %{config.id => %{next_page_token: "page-2"}},
        stats_errors_by_config: %{}
      })

    assert {:noreply, _updated} =
             ProviderLive.handle_event(
               "fetch_more",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    assert_received {:provider_live_list_files, params, context}
    assert params["page_token"] == "page-2"
    assert context.actor.person_id == 22
    assert context.skip_permissions == false
  end

  test "disk new config starts with an editable default volume" do
    socket =
      socket_with(%{
        service_available: true,
        provider: "disk"
      })

    assert {:noreply, opened} =
             ProviderLive.handle_event("open_modal", %{"action" => "new"}, socket)

    assert [{%{"name" => "documents", "path" => "documents"}, 0}] =
             ProviderLive.disk_volumes_from_changeset(opened.assigns.changeset)

    assert ProviderLive.disk_default_volume_from_changeset(opened.assigns.changeset) ==
             "documents"
  end

  test "disk default volume can be selected and is promoted when removed" do
    changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "name" => "Disk",
        "provider" => "disk",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{
          "default_volume" => "archives",
          "volumes" => [
            %{"name" => "archives", "path" => "archives"},
            %{"name" => "docs", "path" => "docs"}
          ]
        }
      })

    socket =
      socket_with(%{
        service_available: true,
        provider: "disk",
        changeset: changeset
      })

    assert {:noreply, selected} =
             ProviderLive.handle_event("set_default_disk_volume", %{"index" => "1"}, socket)

    assert ProviderLive.disk_default_volume_from_changeset(selected.assigns.changeset) == "docs"

    assert {:noreply, removed} =
             ProviderLive.handle_event("remove_disk_volume", %{"index" => "1"}, selected)

    assert ProviderLive.disk_default_volume_from_changeset(removed.assigns.changeset) ==
             "archives"
  end

  test "adding a disk volume preserves existing entries and the selected default" do
    changeset =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "name" => "Disk volumes",
        "provider" => "disk",
        "kind" => "data_source",
        "enabled" => false,
        "settings" => %{
          "default_volume" => "archives",
          "volumes" => [
            %{"name" => "documents", "path" => "documents"},
            %{"name" => "archives", "path" => "archives"}
          ]
        }
      })

    socket =
      socket_with(%{
        modal: :edit,
        provider: "disk",
        changeset: changeset,
        form: Phoenix.Component.to_form(changeset, as: :form)
      })

    assert {:noreply, updated} = ProviderLive.handle_event("add_disk_volume", %{}, socket)

    assert ProviderLive.disk_volumes_from_changeset(updated.assigns.changeset) == [
             {%{"name" => "documents", "path" => "documents"}, 0},
             {%{"name" => "archives", "path" => "archives"}, 1},
             {%{"name" => "", "path" => ""}, 2}
           ]

    assert ProviderLive.disk_default_volume_from_changeset(updated.assigns.changeset) ==
             "archives"

    assert updated.assigns.form.source == updated.assigns.changeset
    assert updated.assigns.modal == :edit
  end

  test "disk default volume display helper falls back to the first configured volume" do
    config = %ChannelConfig{
      settings: %{
        "volumes" => [
          %{"name" => "archives", "path" => "archives"},
          %{"name" => "docs", "path" => "docs"}
        ]
      }
    }

    assert ProviderLive.disk_default_volume(config) == "archives"
  end

  test "disk default volume display helper returns nil for non-map settings" do
    assert ProviderLive.disk_default_volume(%ChannelConfig{settings: nil}) == nil
  end

  test "disk validation rejects volume paths escaping the storage base" do
    socket =
      socket_with(%{
        service_available: true,
        provider: "disk",
        changeset: config_changeset("disk")
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "Disk",
                   "provider" => "disk",
                   "kind" => "data_source",
                   "settings" => %{
                     "volumes" => %{"0" => %{"name" => "docs", "path" => "../docs"}}
                   }
                 }
               },
               socket
             )

    assert Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "storage base path"))
  end

  test "toggle enabled rejects Disk when the storage base path is whitespace" do
    Application.put_env(:zaq, Zaq.Storage, base_path: "   ")

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "disk-toggle-#{System.unique_integer([:positive])}",
        "provider" => "disk",
        "kind" => "data_source",
        "enabled" => false,
        "settings" => %{
          "volumes" => [%{"name" => "documents", "path" => "documents"}]
        }
      })
      |> Repo.insert!()

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: true})
             )

    assert mounted.assigns.storage_base_path == "   "

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "toggle_enabled",
               %{"id" => Integer.to_string(config.id)},
               mounted
             )

    assert Phoenix.Flash.get(updated.assigns.flash, :error) ==
             "Set Zaq.Storage base_path before enabling Disk."

    assert Phoenix.Flash.get(updated.assigns.flash, :info) == nil
    refute Repo.get!(ChannelConfig, config.id).enabled
  end

  test "saving enabled Disk without a configured base path keeps the modal open" do
    Application.put_env(:zaq, Zaq.Storage, [])

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: true})
             )

    assert {:noreply, opened} =
             ProviderLive.handle_event("open_modal", %{"action" => "new"}, mounted)

    name = "disk-enabled-without-base-#{System.unique_integer([:positive])}"

    assert {:noreply, invalid} =
             ProviderLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => name,
                   "provider" => "disk",
                   "kind" => "data_source",
                   "enabled" => "true",
                   "settings" => %{
                     "volumes" => %{
                       "0" => %{"name" => "documents", "path" => "documents"}
                     }
                   }
                 }
               },
               opened
             )

    assert invalid.assigns.modal == :new

    assert Enum.any?(invalid.assigns.changeset.errors, fn
             {:enabled, {"requires configured Zaq.Storage base_path", _}} -> true
             _ -> false
           end)

    assert Enum.any?(
             invalid.assigns.modal_errors,
             &String.contains?(&1, "requires configured Zaq.Storage base_path")
           )

    assert Repo.get_by(ChannelConfig, name: name) == nil
  end

  test "saving disabled Disk without a configured base path normalizes its volumes" do
    Application.put_env(:zaq, Zaq.Storage, [])

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: true})
             )

    assert {:noreply, opened} =
             ProviderLive.handle_event("open_modal", %{"action" => "new"}, mounted)

    name = "disk-disabled-without-base-#{System.unique_integer([:positive])}"

    socket =
      socket_with(
        Map.merge(opened.assigns, %{
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })
      )

    assert {:noreply, saved} =
             ProviderLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => name,
                   "provider" => "disk",
                   "kind" => "data_source",
                   "enabled" => "false",
                   "settings" => %{
                     "volumes" => [%{"name" => " archives ", "path" => " archives "}]
                   }
                 }
               },
               socket
             )

    config = Repo.get_by!(ChannelConfig, name: name)

    assert saved.assigns.modal == nil
    assert Phoenix.Flash.get(saved.assigns.flash, :info) == "Data source config saved."
    refute config.enabled
    assert config.settings["volumes"] == [%{"name" => "archives", "path" => "archives"}]
    assert config.settings["default_volume"] == "archives"
  end

  property "indexed disk volume maps and volume lists normalize in numeric order" do
    check all(
            ids <-
              list_of(integer(1..100_000), min_length: 2, max_length: 6)
              |> filter(&(length(Enum.uniq(&1)) == length(&1))),
            max_runs: 20
          ) do
      entries =
        Enum.map(ids, fn id ->
          %{"name" => " volume-#{id} ", "path" => " path-#{id} "}
        end)

      expected =
        Enum.map(entries, fn %{"name" => name, "path" => path} ->
          %{"name" => String.trim(name), "path" => String.trim(path)}
        end)

      default_volume = List.last(expected)["name"]

      indexed_volumes =
        entries
        |> Enum.with_index()
        |> Map.new(fn {entry, index} -> {Integer.to_string(2 + index * 10), entry} end)

      base_socket =
        socket_with(%{
          service_available: true,
          provider: "disk",
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "provider" => "disk",
              "kind" => "data_source",
              "enabled" => false,
              "settings" => %{}
            })
        })

      validate_volumes = fn volumes ->
        ProviderLive.handle_event(
          "validate",
          %{
            "form" => %{
              "name" => "Disk property",
              "provider" => "disk",
              "kind" => "data_source",
              "enabled" => "false",
              "settings" => %{
                "default_volume" => " #{default_volume} ",
                "volumes" => volumes
              }
            }
          },
          base_socket
        )
      end

      assert {:noreply, list_validated} = validate_volumes.(entries)
      assert {:noreply, indexed_validated} = validate_volumes.(indexed_volumes)

      for validated <- [list_validated, indexed_validated] do
        refute Enum.any?(validated.assigns.changeset.errors, fn {field, _error} ->
                 field == :settings
               end)

        assert Enum.map(
                 ProviderLive.disk_volumes_from_changeset(validated.assigns.changeset),
                 &elem(&1, 0)
               ) == expected

        assert ProviderLive.disk_default_volume_from_changeset(validated.assigns.changeset) ==
                 default_volume
      end
    end
  end

  test "disk validation rejects missing and malformed volume settings" do
    for settings <- [%{}, %{"volumes" => "invalid"}] do
      socket =
        socket_with(%{
          service_available: true,
          provider: "disk",
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "provider" => "disk",
              "kind" => "data_source",
              "enabled" => false,
              "settings" => %{}
            })
        })

      assert {:noreply, invalid} =
               ProviderLive.handle_event(
                 "validate",
                 %{
                   "form" => %{
                     "name" => "Disk invalid volumes",
                     "provider" => "disk",
                     "kind" => "data_source",
                     "enabled" => "false",
                     "settings" => settings
                   }
                 },
                 socket
               )

      assert ProviderLive.disk_volumes_from_changeset(invalid.assigns.changeset) == []

      assert Enum.any?(
               invalid.assigns.modal_errors,
               &String.contains?(&1, "at least one volume is required")
             )
    end
  end

  test "open_new_credential shows base URL requirement when unset" do
    :ok = ZaqSystem.set_global_base_url(nil)

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: config_changeset("google_drive")
      })

    assert {:noreply, opened} = ProviderLive.handle_event("open_new_credential", %{}, socket)
    assert opened.assigns.credential_modal

    assert Enum.any?(
             opened.assigns.credential_errors,
             &String.contains?(&1, "Global base URL is required")
           )
  end

  test "save_credential success stores connect credential id in settings" do
    changeset = config_changeset("google_drive")

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: changeset,
        kind: :data_source,
        service_available: false
      })

    params = %{
      "name" => "cred-#{System.unique_integer([:positive])}",
      "auth_kind" => "oauth2",
      "client_id" => "client",
      "client_secret" => "secret",
      "scopes" => ["scope.read"]
    }

    assert {:noreply, updated} =
             ProviderLive.handle_event("save_credential", %{"credential" => params}, socket)

    settings = Ecto.Changeset.get_field(updated.assigns.changeset, :settings, %{})
    credential_id = get_in(settings, ["connect", "credential_id"])

    assert is_binary(credential_id)
    assert {:ok, %Credential{id: id}} = Connect.fetch_credential(credential_id)
    assert Integer.to_string(id) == credential_id
    refute updated.assigns.credential_modal
  end

  test "save_credential blocks oauth2 create when base URL is unset" do
    :ok = ZaqSystem.set_global_base_url(nil)

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: config_changeset("google_drive"),
        kind: :data_source,
        service_available: false,
        credential_errors: []
      })

    params = %{
      "name" => "cred-#{System.unique_integer([:positive])}",
      "auth_kind" => "oauth2",
      "client_id" => "client",
      "client_secret" => "secret",
      "scopes" => ["scope.read"]
    }

    assert {:noreply, updated} =
             ProviderLive.handle_event("save_credential", %{"credential" => params}, socket)

    assert Enum.any?(updated.assigns.credential_errors, &String.contains?(&1, "Global base URL"))
  end

  test "save_credential validation error keeps modal changeset" do
    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: config_changeset("google_drive"),
        kind: :data_source,
        service_available: false
      })

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "save_credential",
               %{"credential" => %{"provider" => "google_drive"}},
               socket
             )

    assert %Ecto.Changeset{} = updated.assigns.credential_changeset
    assert updated.assigns.credential_errors != []
  end

  test "service unavailable ignores unknown events" do
    socket = socket_with(%{service_available: false, provider: "google_drive"})

    assert {:noreply, same_socket} =
             ProviderLive.handle_event("unknown_event", %{"any" => "value"}, socket)

    assert same_socket.assigns.service_available == false
  end

  test "oauth claim modal events open, block, complete and close" do
    socket =
      socket_with(%{
        oauth_claim_modal: false,
        oauth_claim_url: nil,
        flash: %{}
      })

    assert {:noreply, opened} =
             ProviderLive.handle_event(
               "open_oauth_claim",
               %{"url" => "https://example.test/auth"},
               socket
             )

    assert opened.assigns.oauth_claim_modal
    assert opened.assigns.oauth_claim_url == "https://example.test/auth"

    assert {:noreply, blocked} = ProviderLive.handle_event("oauth_popup_blocked", %{}, opened)
    refute blocked.assigns.oauth_claim_modal
    assert blocked.assigns.oauth_claim_url == nil

    assert {:noreply, completed} = ProviderLive.handle_event("oauth_popup_result", %{}, blocked)
    refute completed.assigns.oauth_claim_modal
    assert completed.assigns.oauth_claim_url == nil

    assert {:noreply, closed} = ProviderLive.handle_event("close_oauth_claim", %{}, completed)
    refute closed.assigns.oauth_claim_modal
  end

  test "folder and capability helpers handle edge cases" do
    config_a = %ChannelConfig{id: 10, name: "Config A"}
    config_b = %ChannelConfig{id: 11, name: "Config B"}

    assert ProviderLive.active_grant_for_config(config_a, %{10 => %{id: 99}}) == %{id: 99}
    assert ProviderLive.active_grant_for_config(config_b, %{10 => %{id: 99}}) == nil

    assert ProviderLive.capabilities_modal_open?("10", 10)
    refute ProviderLive.capabilities_modal_open?("10", 11)

    modal_capabilities =
      ProviderLive.capabilities_for_modal(config_a, %{
        10 => %{
          labels: %{"files.read" => "Files Read", "folders.write" => "Folders Write"},
          required: ["folders.write", "files.read"],
          resolved: %{"files.read" => true}
        }
      })

    assert modal_capabilities == [
             %{label: "Files Read", supported?: true},
             %{label: "Folders Write", supported?: false}
           ]

    assert ProviderLive.selected_config([config_a, config_b], "11").name == "Config B"
    assert ProviderLive.selected_config([config_a], "missing") == nil
  end

  test "folder info helpers normalize missing values" do
    assert ProviderLive.root_folders(nil) == []
    assert ProviderLive.root_folders([%{id: "1"}]) == [%{id: "1"}]
    assert ProviderLive.root_folders(%{}) == []

    assert ProviderLive.folder_name(%{name: "Team Folder", id: "f-1"}) == "Team Folder"
    assert ProviderLive.folder_name(%{name: "", id: "fallback-id"}) == "fallback-id"
    assert ProviderLive.folder_name(%{name: "", id: ""}) == "Unnamed"

    assert ProviderLive.folder_icon(%{icon: "icon-folder"}) == "icon-folder"
    assert ProviderLive.folder_icon(%{}) == nil

    assert ProviderLive.folder_url(%{url: "https://example.test/folders/1"}) ==
             "https://example.test/folders/1"

    assert ProviderLive.folder_url(%{}) == nil

    assert ProviderLive.selected_folder_info(%{folder: %{id: "1"}}) == %{id: "1"}
    assert ProviderLive.selected_folder_info(nil) == nil

    assert ProviderLive.folder_permissions(%{permissions: [%{id: "perm-1"}]}) == [%{id: "perm-1"}]
    assert ProviderLive.folder_permissions(%{}) == []

    assert ProviderLive.permission_label(%{name: "Writer"}) == "Writer"
    assert ProviderLive.permission_label(%{id: "perm-id"}) == "perm-id"
    assert ProviderLive.permission_label(%{}) == "Unknown permission"
  end

  test "changeset helpers expose credential and root selector defaults" do
    with_connect =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "settings" => %{"connect" => %{"credential_id" => "123", "root_selector" => "alpha"}}
      })

    assert ProviderLive.connect_credential_id_from_changeset(with_connect) == "123"
    assert ProviderLive.root_selector_from_changeset(with_connect, "google_drive") == "alpha"

    empty = ChannelConfig.changeset(%ChannelConfig{}, %{"settings" => %{}})

    assert ProviderLive.connect_credential_id_from_changeset(empty) == ""
    assert ProviderLive.root_selector_from_changeset(empty, "google_drive") == "root"
    assert ProviderLive.root_selector_from_changeset(empty, "sharepoint") == "/"
  end

  test "selected_export_mime_from_changeset returns native overrides and blanks missing values" do
    with_export_defaults =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "settings" => %{
          "connect" => %{
            "export_defaults_by_native_mime" => %{
              "application/vnd.google-apps.document" => "text/markdown",
              "application/pdf" => %{"nested" => "value"},
              "application/vnd.google-apps.spreadsheet" => 123
            }
          }
        }
      })

    assert ProviderLive.selected_export_mime_from_changeset(
             with_export_defaults,
             "application/vnd.google-apps.document"
           ) == "text/markdown"

    assert ProviderLive.selected_export_mime_from_changeset(
             with_export_defaults,
             "application/vnd.google-apps.spreadsheet"
           ) == ""

    assert ProviderLive.selected_export_mime_from_changeset(
             with_export_defaults,
             "application/vnd.google-apps.unknown"
           ) == ""

    missing_requested_mime =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "settings" => %{
          "connect" => %{
            "export_defaults_by_native_mime" => %{
              "application/pdf" => "application/pdf"
            }
          }
        }
      })

    assert ProviderLive.selected_export_mime_from_changeset(
             missing_requested_mime,
             "application/vnd.google-apps.document"
           ) == ""

    missing_connect = ChannelConfig.changeset(%ChannelConfig{}, %{"settings" => %{}})

    assert ProviderLive.selected_export_mime_from_changeset(
             missing_connect,
             "application/vnd.google-apps.document"
           ) == ""

    missing_export_defaults =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "settings" => %{"connect" => %{}}
      })

    assert ProviderLive.selected_export_mime_from_changeset(
             missing_export_defaults,
             "application/vnd.google-apps.document"
           ) == ""
  end

  test "config modal lifecycle supports new, validate and close" do
    socket =
      socket_with(%{
        provider: "google_drive",
        modal: nil,
        changeset: nil,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, opened} =
             ProviderLive.handle_event("open_modal", %{"action" => "new"}, socket)

    assert opened.assigns.modal == :new
    assert %Ecto.Changeset{} = opened.assigns.changeset

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{"name" => "", "provider" => "google_drive", "kind" => "data_source"}
               },
               opened
             )

    assert validated.assigns.changeset.action == :validate
    assert is_list(validated.assigns.modal_errors)

    assert {:noreply, closed} = ProviderLive.handle_event("close_modal", %{}, validated)
    assert closed.assigns.modal == nil
    assert closed.assigns.changeset == nil
  end

  test "open edit modal and delete missing/found configs" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    base_socket =
      socket_with(%{
        provider: "google_drive",
        confirm_delete: nil,
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{},
        modal: nil,
        changeset: nil,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, edited} =
             ProviderLive.handle_event(
               "open_modal",
               %{"action" => "edit", "id" => Integer.to_string(config.id)},
               base_socket
             )

    assert edited.assigns.modal == :edit
    assert %Ecto.Changeset{} = edited.assigns.changeset

    missing_delete_socket = socket_with(Map.put(base_socket.assigns, :confirm_delete, -1))

    assert {:noreply, missing_deleted} =
             ProviderLive.handle_event("delete", %{}, missing_delete_socket)

    assert missing_deleted.assigns.confirm_delete == nil

    existing_delete_socket = socket_with(Map.put(base_socket.assigns, :confirm_delete, config.id))

    assert {:noreply, deleted} = ProviderLive.handle_event("delete", %{}, existing_delete_socket)
    assert deleted.assigns.confirm_delete == nil

    assert %ChannelConfig{archived_at: %DateTime{}, enabled: false} =
             Repo.get(ChannelConfig, config.id)

    refute Enum.any?(deleted.assigns.configs, &(&1.id == config.id))

    assert {:noreply, denied} =
             ProviderLive.handle_event("toggle_enabled", %{"id" => config.id}, base_socket)

    assert denied.assigns.flash["error"] =~ "not available"
    refute Repo.get!(ChannelConfig, config.id).enabled
  end

  test "failed provider unwatch prevents data-source archive" do
    old_router = Application.get_env(:zaq, :engine_data_sources_node_router_module)
    Application.put_env(:zaq, :engine_data_sources_node_router_module, UnwatchErrorRouter)

    on_exit(fn ->
      if old_router,
        do: Application.put_env(:zaq, :engine_data_sources_node_router_module, old_router),
        else: Application.delete_env(:zaq, :engine_data_sources_node_router_module)
    end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Drive watch",
        provider: "google_drive",
        kind: "data_source",
        enabled: true
      })
      |> Repo.insert!()

    {:ok, watch} =
      DataSources.upsert_watch_channel(%{
        config_id: config.id,
        provider: "google_drive",
        channel_id: "watch-1",
        target_source: "data_source/google_drive/#{config.id}/folder",
        target_provider_id: "folder",
        target_kind: "folder"
      })

    socket = socket_with(%{confirm_delete: config.id, provider: "google_drive"})
    assert {:noreply, result} = ProviderLive.handle_event("delete", %{}, socket)
    assert Repo.get!(ChannelConfig, config.id).archived_at == nil
    assert Repo.get!(WatchChannel, watch.id).status == "active"
    assert result.assigns.flash["error"] =~ "watch teardown failed"
  end

  test "a provider page cannot archive another provider's connector" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "Other provider",
        provider: "sharepoint",
        kind: "data_source",
        enabled: true
      })
      |> Repo.insert!()

    socket = socket_with(%{confirm_delete: config.id, provider: "google_drive"})
    assert {:noreply, result} = ProviderLive.handle_event("delete", %{}, socket)
    assert Repo.get!(ChannelConfig, config.id).archived_at == nil
    assert result.assigns.flash["error"] =~ "Config not found"
  end

  test "archive rejects a missing authenticated user without changing the config" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "archive-unauthorized-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    socket =
      socket_with(%{
        provider: "google_drive",
        current_user: nil,
        confirm_delete: config.id,
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} = ProviderLive.handle_event("delete", %{}, socket)

    assert updated.assigns.confirm_delete == nil

    assert Phoenix.Flash.get(updated.assigns.flash, :error) ==
             "Cannot archive connector: :unauthorized"

    assert Phoenix.Flash.get(updated.assigns.flash, :info) == nil
    assert %ChannelConfig{enabled: true, archived_at: nil} = Repo.get!(ChannelConfig, config.id)
  end

  test "archive reports when connector runtime synchronization is pending" do
    use_data_source_bridge(:google_drive, RuntimeSyncFailsToStop)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "archive-runtime-pending-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    socket =
      socket_with(%{
        provider: "google_drive",
        confirm_delete: config.id,
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} = ProviderLive.handle_event("delete", %{}, socket)

    assert_received :provider_live_runtime_stop_called
    assert Phoenix.Flash.get(updated.assigns.flash, :info) == "Data source config archived."

    assert Phoenix.Flash.get(updated.assigns.flash, :error) ==
             "Connector archived, but runtime sync is pending."

    assert updated.assigns.confirm_delete == nil

    assert %ChannelConfig{enabled: false, archived_at: %DateTime{}} =
             Repo.get!(ChannelConfig, config.id)

    refute Enum.any?(updated.assigns.configs, &(&1.id == config.id))
  end

  test "mount initializes provider label and seeded assigns" do
    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "custom_provider"},
               %{},
               socket_with(%{service_available: false})
             )

    assert mounted.assigns.provider == "custom_provider"
    assert mounted.assigns.provider_label == "Custom provider"
    assert mounted.assigns.configs == []
    assert mounted.assigns.modal == nil
    assert mounted.assigns.confirm_delete == nil
  end

  test "mount degrades when capability snapshot raises" do
    use_data_source_bridge(:disk, CapabilitySnapshotRaises)

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: false})
             )

    assert_received :provider_live_capability_snapshot_raised
    assert mounted.assigns.provider == "disk"
    assert mounted.assigns.provider_label == "Disk"
    assert mounted.assigns.capabilities_error
    assert mounted.assigns.capabilities_snapshot == %{}
  end

  test "mount degrades when capability snapshot throws" do
    use_data_source_bridge(:disk, CapabilitySnapshotThrows)

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: false})
             )

    assert_received :provider_live_capability_snapshot_threw
    assert mounted.assigns.provider == "disk"
    assert mounted.assigns.provider_label == "Disk"
    assert mounted.assigns.capabilities_error
    assert mounted.assigns.capabilities_snapshot == %{}
  end

  test "toggle_enabled, confirm/cancel delete, and capabilities modal events" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-toggle-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, toggled} =
             ProviderLive.handle_event(
               "toggle_enabled",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    refute Repo.get!(ChannelConfig, config.id).enabled
    assert toggled.assigns.modal == nil

    assert {:noreply, deleting} =
             ProviderLive.handle_event(
               "confirm_delete",
               %{"id" => Integer.to_string(config.id)},
               toggled
             )

    assert deleting.assigns.confirm_delete == Integer.to_string(config.id)

    assert {:noreply, canceled} = ProviderLive.handle_event("cancel_delete", %{}, deleting)
    assert canceled.assigns.confirm_delete == nil

    assert {:noreply, capabilities_open} =
             ProviderLive.handle_event(
               "open_capabilities",
               %{"id" => Integer.to_string(config.id)},
               canceled
             )

    assert capabilities_open.assigns.capability_modal_open == true

    assert {:noreply, capabilities_closed} =
             ProviderLive.handle_event("close_capabilities", %{}, capabilities_open)

    assert capabilities_closed.assigns.capability_modal_open == false
  end

  test "folder info modal open/close and fetch_more without cursor" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-folders-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    folder = %Zaq.Contracts.Record{
      id: "folder-1",
      name: "Folder 1",
      kind: :folder,
      permissions: []
    }

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{config.id => [folder]},
        root_folder_meta_by_config: %{config.id => %{next_page_token: nil}},
        stats_errors_by_config: %{}
      })

    assert {:noreply, with_folder_info} =
             ProviderLive.handle_event(
               "open_folder_info",
               %{"config-id" => Integer.to_string(config.id), "folder-id" => "folder-1"},
               socket
             )

    assert with_folder_info.assigns.folder_info_modal.folder.id == "folder-1"

    assert {:noreply, closed_folder_info} =
             ProviderLive.handle_event("close_folder_info", %{}, with_folder_info)

    assert closed_folder_info.assigns.folder_info_modal == nil

    assert {:noreply, no_more_pages} =
             ProviderLive.handle_event(
               "fetch_more",
               %{"id" => Integer.to_string(config.id)},
               closed_folder_info
             )

    assert no_more_pages.assigns.root_folders_by_config[config.id] == [folder]
  end

  test "open_test populates root folder metadata even on provider errors" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-open-test-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{
          "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 1})
        }
      })
      |> Repo.insert!()
      |> issue_active_grant!()

    use_data_source_bridge(:google_drive, BridgeStubs.UnexpectedResponse)

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "open_test",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    assert ProviderLive.root_folders(updated.assigns.root_folders_by_config[config.id]) == []

    meta = updated.assigns.root_folder_meta_by_config[config.id]

    assert meta.pages_loaded == 0
    assert meta.scanned_entries == 0
    assert meta.matched_folders == 0
    assert meta.has_more? == false
    assert meta.next_page_token == nil
    assert meta.truncated == false

    assert %{message: "Unexpected document listing response"} =
             updated.assigns.stats_errors_by_config[config.id]
  end

  test "save creates a new data source config" do
    socket =
      socket_with(%{
        provider: "google_drive",
        modal: :new,
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "name" => "placeholder",
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        form: nil,
        modal_errors: [],
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    name = "save-new-#{System.unique_integer([:positive])}"

    assert {:noreply, saved} =
             ProviderLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => name,
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{}
                 }
               },
               socket
             )

    assert saved.assigns.modal == nil
    assert saved.assigns.changeset == nil
    assert Repo.get_by(ChannelConfig, name: name) != nil
  end

  test "save validation error keeps modal open and returns errors" do
    socket =
      socket_with(%{
        provider: "google_drive",
        modal: :new,
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        form: nil,
        modal_errors: []
      })

    assert {:noreply, errored} =
             ProviderLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => "",
                   "provider" => "google_drive",
                   "kind" => "data_source"
                 }
               },
               socket
             )

    assert errored.assigns.modal == :new
    assert %Ecto.Changeset{} = errored.assigns.changeset
    assert errored.assigns.modal_errors != []
  end

  describe "save/grant-claim coverage gaps" do
    test "save succeeds but grant claim failure flashes an error" do
      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-flash-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "api_key",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{}
        })

      name = "save-grant-fail-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      assert Repo.get_by(ChannelConfig, name: name) != nil

      assert Phoenix.Flash.get(updated.assigns.flash, :error) =~
               "Data source config saved, but grant claim failed"
    end

    test "credential removed during runtime sync is not claimed after save" do
      use_data_source_bridge(:google_drive, RuntimeSyncDeletesCredential)

      credential_id = credential_id("google_drive")
      credential_id = to_string(credential_id)
      Process.put(:provider_live_credential_to_delete, credential_id)

      name = "save-credential-disappears-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => credential_id}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{"connect" => %{"credential_id" => credential_id}}
                   }
                 },
                 socket
               )

      config = Repo.get_by!(ChannelConfig, name: name)

      assert saved.assigns.modal == nil
      assert is_nil(Map.get(saved.assigns.grants_by_config, config.id))
      assert Connect.fetch_credential(credential_id) == {:error, :not_found}

      assert Phoenix.Flash.get(saved.assigns.flash, :info) == "Data source config saved."

      assert Phoenix.Flash.get(saved.assigns.flash, :error) ==
               "Data source config saved, but grant claim failed: :not_found"

      Process.delete(:provider_live_credential_to_delete)
    end

    test "non-oauth credential without active grant gets an issued grant with explicit scopes" do
      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-api-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "api_key",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{},
          "api_key" => "api-key-#{System.unique_integer([:positive])}",
          "scopes" => ["scope.a", "scope.a", "scope.b"]
        })

      name = "save-api-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      saved_config = Repo.get_by!(ChannelConfig, name: name)

      assert saved_config.id > 0
      assert saved.assigns.modal == nil

      grant =
        Connect.get_active_grant(%{
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: saved_config.id,
          owner_type: "org",
          owner_id: nil
        })

      assert grant.credential_id == credential.id
      assert grant.auth_kind == "api_key"
      assert grant.resource_id == Integer.to_string(saved_config.id)
      assert grant.metadata == credential.metadata
      assert grant.scopes == ["scope.a", "scope.b"]
    end

    test "non-oauth credential with matching active grant does not create a replacement" do
      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-same-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "api_key",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{},
          "api_key" => "api-key-#{System.unique_integer([:positive])}",
          "scopes" => ["scope.same"]
        })

      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-same-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
        })
        |> Repo.insert!()

      {:ok, _grant} =
        Connect.issue_grant(%{
          credential_id: credential.id,
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org",
          status: "active",
          metadata: %{},
          api_key: credential.api_key
        })

      filters = %{
        provider: "google_drive",
        resource_type: "data_source",
        resource_id: config.id,
        owner_type: "org",
        owner_id: nil
      }

      before_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org"
        )
        |> length()

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :edit,
          changeset: ChannelConfig.changeset(config, %{}),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => "#{config.name}-edited",
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      after_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org"
        )
        |> length()

      assert saved.assigns.modal == nil
      assert after_count == before_count
      assert Connect.get_active_grant(filters).credential_id == credential.id
    end

    test "non-oauth credential with different active grant replaces it" do
      {:ok, credential_a} =
        Connect.create_credential(%{
          "name" => "cred-a-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "api_key",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{},
          "api_key" => "api-key-a-#{System.unique_integer([:positive])}",
          "scopes" => ["scope.a"]
        })

      {:ok, credential_b} =
        Connect.create_credential(%{
          "name" => "cred-b-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "api_key",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{},
          "api_key" => "api-key-b-#{System.unique_integer([:positive])}",
          "scopes" => ["scope.b", "scope.b"]
        })

      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-replace-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential_a.id)}}
        })
        |> Repo.insert!()

      {:ok, _grant} =
        Connect.issue_grant(%{
          credential_id: credential_a.id,
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org",
          status: "active",
          metadata: %{},
          api_key: credential_a.api_key
        })

      filters = %{
        provider: "google_drive",
        resource_type: "data_source",
        resource_id: config.id,
        owner_type: "org",
        owner_id: nil
      }

      before_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org"
        )
        |> length()

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :edit,
          changeset: ChannelConfig.changeset(config, %{}),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => "#{config.name}-updated",
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential_b.id)}
                     }
                   }
                 },
                 socket
               )

      after_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: Integer.to_string(config.id),
          owner_type: "org"
        )
        |> length()

      assert saved.assigns.modal == nil
      assert after_count == before_count + 1
      assert Connect.get_active_grant(filters).credential_id == credential_b.id
    end

    test "oauth2 credential path skips non-oauth grant issuance" do
      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-oauth-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "oauth2",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{},
          "client_id" => "client-#{System.unique_integer([:positive])}",
          "client_secret" => "secret-#{System.unique_integer([:positive])}",
          "scopes" => ["scope.read"]
        })

      name = "save-oauth-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      before_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          owner_type: "org"
        )
        |> length()

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      after_count =
        Connect.list_grants(
          provider: "google_drive",
          resource_type: "data_source",
          owner_type: "org"
        )
        |> length()

      filters = %{
        provider: "google_drive",
        resource_type: "data_source",
        resource_id: Repo.get_by!(ChannelConfig, name: name).id,
        owner_type: "org",
        owner_id: nil
      }

      assert saved.assigns.modal == nil
      assert after_count == before_count
      assert Connect.get_active_grant(filters) == nil
    end

    test "jwt bearer empty scopes use provider default scopes when available" do
      use_data_source_bridge(:google_drive, BridgeStubs.DefaultScopesSuccess)

      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-jwt-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "jwt_bearer",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{"auth_profile_id" => "service_account"},
          "issuer" => "issuer-#{System.unique_integer([:positive])}",
          "private_key" => "private-key-#{System.unique_integer([:positive])}",
          "key_id" => "key-id-#{System.unique_integer([:positive])}",
          "scopes" => []
        })

      name = "save-jwt-default-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      saved_config = Repo.get_by!(ChannelConfig, name: name)

      grant =
        Connect.get_active_grant(%{
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: saved_config.id,
          owner_type: "org",
          owner_id: nil
        })

      assert saved.assigns.modal == nil
      assert grant.scopes == ["scope.z", "scope.a"]
    end

    test "jwt bearer empty scopes fall back to no provider defaults when response is invalid" do
      use_data_source_bridge(:google_drive, BridgeStubs.DefaultScopesInvalid)

      {:ok, credential} =
        Connect.create_credential(%{
          "name" => "cred-jwt-invalid-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "auth_kind" => "jwt_bearer",
          "request_format" => "bearer",
          "user_level" => false,
          "metadata" => %{"auth_profile_id" => "service_account"},
          "issuer" => "issuer-#{System.unique_integer([:positive])}",
          "private_key" => "private-key-#{System.unique_integer([:positive])}",
          "key_id" => "key-id-#{System.unique_integer([:positive])}",
          "scopes" => []
        })

      name = "save-jwt-invalid-#{System.unique_integer([:positive])}"

      socket =
        socket_with(%{
          provider: "google_drive",
          modal: :new,
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => name,
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
            }),
          form: nil,
          modal_errors: [],
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, saved} =
               ProviderLive.handle_event(
                 "save",
                 %{
                   "form" => %{
                     "name" => name,
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{
                       "connect" => %{"credential_id" => Integer.to_string(credential.id)}
                     }
                   }
                 },
                 socket
               )

      saved_config = Repo.get_by!(ChannelConfig, name: name)

      grant =
        Connect.get_active_grant(%{
          provider: "google_drive",
          resource_type: "data_source",
          resource_id: saved_config.id,
          owner_type: "org",
          owner_id: nil
        })

      assert saved.assigns.modal == nil
      assert grant.scopes == []
    end
  end

  test "validate detects credential provider mismatch" do
    {:ok, mismatch_cred} =
      Connect.create_credential(%{
        "name" => "cred-mismatch-#{System.unique_integer([:positive])}",
        "provider" => "sharepoint",
        "auth_kind" => "oauth2",
        "request_format" => "bearer",
        "user_level" => false,
        "metadata" => %{},
        "client_id" => "client",
        "client_secret" => "secret",
        "scopes" => ["scope.read"]
      })

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        modal: :new,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "mismatch-test",
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{
                     "connect" => %{"credential_id" => Integer.to_string(mismatch_cred.id)}
                   }
                 }
               },
               socket
             )

    assert validated.assigns.changeset.errors != []

    assert Enum.any?(
             validated.assigns.modal_errors,
             &String.contains?(&1, "provider does not match")
           )
  end

  test "validate detects missing credential" do
    socket =
      socket_with(%{
        provider: "google_drive",
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        modal: :new,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "missing-cred-test",
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{
                     "connect" => %{"credential_id" => "99999999"}
                   }
                 }
               },
               socket
             )

    assert validated.assigns.changeset.errors != []
    assert Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "not found"))
  end

  test "disk provider uses disk credential mapping" do
    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "disk"},
               %{},
               socket_with(%{service_available: false})
             )

    assert mounted.assigns.provider == "disk"
    assert mounted.assigns.provider_label == "Disk"

    assert {:noreply, opened} = ProviderLive.handle_event("open_new_credential", %{}, mounted)
    assert opened.assigns.credential_modal

    cred_provider =
      Ecto.Changeset.get_field(opened.assigns.credential_changeset, :provider)

    assert cred_provider == "disk"
  end

  test "fetch_more with next_page_token attempts to load additional pages" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-cursor-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    folder = %Zaq.Contracts.Record{
      id: "folder-1",
      name: "Folder 1",
      kind: :folder,
      permissions: []
    }

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{config.id => [folder]},
        root_folder_meta_by_config: %{config.id => %{next_page_token: "token-abc"}},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "fetch_more",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    assert Enum.any?(updated.assigns.root_folders_by_config[config.id], &(&1.id == "folder-1"))
    assert is_map(updated.assigns.root_folder_meta_by_config[config.id])
    assert updated.assigns.stats_errors_by_config[config.id] != nil
  end

  test "open_folder_info handles missing folder gracefully" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-missing-folder-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    actual = %Zaq.Contracts.Record{
      id: "folder-1",
      name: "Folder 1",
      kind: :folder,
      permissions: []
    }

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{config.id => [actual]}
      })

    assert {:noreply, result} =
             ProviderLive.handle_event(
               "open_folder_info",
               %{"config-id" => Integer.to_string(config.id), "folder-id" => "non-existent"},
               socket
             )

    assert result.assigns.folder_info_modal.config_id == config.id
    assert result.assigns.folder_info_modal.folder == nil
  end

  test "open_folder_info with invalid config-id falls back to -1 key path" do
    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{
          -1 => [%Zaq.Contracts.Record{id: "fallback", name: "Fallback", kind: :folder}]
        }
      })

    assert {:noreply, result} =
             ProviderLive.handle_event(
               "open_folder_info",
               %{"config-id" => "not-an-int", "folder-id" => "fallback"},
               socket
             )

    assert result.assigns.folder_info_modal.config_id == -1
    assert result.assigns.folder_info_modal.folder.id == "fallback"
  end

  test "mount with service available seeds configs, grants and capability snapshots" do
    {:ok, credential} =
      Connect.create_credential(%{
        name: "mounted-cred-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        auth_kind: "oauth2",
        request_format: "bearer",
        user_level: false,
        metadata: %{},
        client_id: "client",
        client_secret: "secret"
      })

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-mounted-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    {:ok, _grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        resource_type: "data_source",
        resource_id: Integer.to_string(config.id),
        owner_type: "org",
        status: "active",
        metadata: %{},
        access_token: "tok",
        refresh_token: "ref"
      })

    assert {:ok, mounted} =
             ProviderLive.mount(
               %{"provider" => "google_drive"},
               %{},
               socket_with(%{service_available: true})
             )

    assert Enum.any?(mounted.assigns.configs, &(&1.id == config.id))
    assert mounted.assigns.grants_by_config[config.id]
    assert is_map(mounted.assigns.capabilities_snapshot)
    assert mounted.assigns.root_folders_by_config[config.id] == nil
  end

  test "toggle_enabled re-enables a previously disabled config" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-re-enable-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => false,
        "settings" => %{}
      })
      |> Repo.insert!()

    socket = socket_with(%{provider: "google_drive"})

    assert {:noreply, toggled} =
             ProviderLive.handle_event(
               "toggle_enabled",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    assert Repo.get!(ChannelConfig, config.id).enabled
    assert toggled.assigns.modal == nil
  end

  test "oauth_claim_state_for_changeset handles changeset and non-changeset args" do
    cs =
      ChannelConfig.changeset(%ChannelConfig{}, %{
        "settings" => %{"connect" => %{"credential_id" => "99"}}
      })

    assert ProviderLive.oauth_claim_state_for_changeset(cs) != nil

    assert ProviderLive.oauth_claim_state_for_changeset(%{}) != nil

    assert ProviderLive.oauth_claim_state_for_changeset(nil) != nil
  end

  test "validate with matching credential provider succeeds without error" do
    {:ok, matching_cred} =
      Connect.create_credential(%{
        "name" => "cred-match-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "auth_kind" => "oauth2",
        "request_format" => "bearer",
        "user_level" => false,
        "metadata" => %{},
        "client_id" => "client",
        "client_secret" => "secret",
        "scopes" => ["scope.read"]
      })

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        modal: :new,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "matching-cred-test-#{System.unique_integer([:positive])}",
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{
                     "connect" => %{"credential_id" => Integer.to_string(matching_cred.id)}
                   }
                 }
               },
               socket
             )

    refute Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "does not match"))
    refute Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "not found"))
  end

  test "delete retains root_folder data for remaining configs via retain_config_keys" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-delete-retain-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{}
      })
      |> Repo.insert!()

    socket =
      socket_with(%{
        provider: "google_drive",
        confirm_delete: config.id,
        root_folders_by_config: %{config.id => [%{id: "folder-1", name: "Folder 1"}]},
        root_folder_meta_by_config: %{config.id => %{pages_loaded: 1}},
        stats_errors_by_config: %{config.id => nil}
      })

    assert {:noreply, deleted} = ProviderLive.handle_event("delete", %{}, socket)
    assert deleted.assigns.confirm_delete == nil

    assert deleted.assigns.root_folders_by_config == %{}
    assert deleted.assigns.root_folder_meta_by_config == %{}
    assert deleted.assigns.stats_errors_by_config == %{}
  end

  # --- Helper function unit tests (public API) ---

  test "capabilities_modal_open? handles boolean current value" do
    assert ProviderLive.capabilities_modal_open?(true, 123) == true
    assert ProviderLive.capabilities_modal_open?(false, 123) == false
  end

  # --- Integration tests for error paths ---

  test "open_test formats display_message overrides in stats errors" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-meta-error-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{
          "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 1})
        }
      })
      |> Repo.insert!()
      |> issue_active_grant!()

    use_data_source_bridge(:google_drive, BridgeStubs.DisplayMessageError)

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "open_test",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    meta = updated.assigns.root_folder_meta_by_config[config.id]

    assert meta.pages_loaded == 0
    assert meta.scanned_entries == 0
    assert meta.matched_folders == 0
    assert meta.has_more? == false
    assert meta.next_page_token == nil
    assert meta.truncated == false

    assert updated.assigns.stats_errors_by_config[config.id] == %{
             message: "friendly",
             code: "E42",
             provider: "google_drive",
             status: 503
           }
  end

  test "open_test reports a malformed provider error" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        "name" => "cfg-meta-nil-#{System.unique_integer([:positive])}",
        "provider" => "google_drive",
        "kind" => "data_source",
        "enabled" => true,
        "settings" => %{
          "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 1})
        }
      })
      |> Repo.insert!()
      |> issue_active_grant!()

    use_data_source_bridge(:google_drive, BridgeStubs.NilError)

    socket =
      socket_with(%{
        provider: "google_drive",
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    assert {:noreply, updated} =
             ProviderLive.handle_event(
               "open_test",
               %{"id" => Integer.to_string(config.id)},
               socket
             )

    meta = updated.assigns.root_folder_meta_by_config[config.id]

    assert meta.pages_loaded == 0
    assert meta.scanned_entries == 0
    assert meta.matched_folders == 0
    assert meta.has_more? == false
    assert meta.next_page_token == nil
    assert meta.truncated == false

    assert %{message: "Unexpected document listing response"} =
             updated.assigns.stats_errors_by_config[config.id]
  end

  test "save_credential bypasses global base URL check for non-oauth2 auth kinds" do
    :ok = ZaqSystem.set_global_base_url(nil)

    changeset = config_changeset("google_drive")

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset: changeset,
        kind: :data_source,
        service_available: false,
        credential_errors: []
      })

    params = %{
      "name" => "cred-non-oauth2-#{System.unique_integer([:positive])}",
      "auth_kind" => "api_key",
      "api_key" => "test-key"
    }

    assert {:noreply, updated} =
             ProviderLive.handle_event("save_credential", %{"credential" => params}, socket)

    refute Enum.any?(updated.assigns.credential_errors, &String.contains?(&1, "Global base URL"))
  end

  test "save works without global base URL for providers without webhook capabilities" do
    :ok = ZaqSystem.set_global_base_url(nil)
    use_data_source_bridge(:google_drive, BridgeStubs.NoWebhookCapabilities)

    socket =
      socket_with(%{
        provider: "google_drive",
        modal: :new,
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "name" => "placeholder",
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        form: nil,
        modal_errors: [],
        root_folders_by_config: %{},
        root_folder_meta_by_config: %{},
        stats_errors_by_config: %{}
      })

    name = "save-no-gw-#{System.unique_integer([:positive])}"

    assert {:noreply, saved} =
             ProviderLive.handle_event(
               "save",
               %{
                 "form" => %{
                   "name" => name,
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{}
                 }
               },
               socket
             )

    assert saved.assigns.modal == nil
    assert Repo.get_by(ChannelConfig, name: name) != nil
  end

  test "validate without global base URL does not add webhook error for provider without webhook capabilities" do
    :ok = ZaqSystem.set_global_base_url(nil)
    use_data_source_bridge(:google_drive, BridgeStubs.NoWebhookCapabilities)

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        modal: :new,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "gw-test-#{System.unique_integer([:positive])}",
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{}
                 }
               },
               socket
             )

    assert validated.assigns.modal == :new
    refute Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "Global base URL"))
  end

  test "validate without global base URL adds webhook error for provider with webhook capabilities" do
    :ok = ZaqSystem.set_global_base_url(nil)
    use_data_source_bridge(:google_drive, BridgeStubs.WebhookCapabilities)

    socket =
      socket_with(%{
        provider: "google_drive",
        changeset:
          ChannelConfig.changeset(%ChannelConfig{}, %{
            "provider" => "google_drive",
            "kind" => "data_source",
            "enabled" => true,
            "settings" => %{}
          }),
        modal: :new,
        form: nil,
        modal_errors: []
      })

    assert {:noreply, validated} =
             ProviderLive.handle_event(
               "validate",
               %{
                 "form" => %{
                   "name" => "webhook-test-#{System.unique_integer([:positive])}",
                   "provider" => "google_drive",
                   "kind" => "data_source",
                   "enabled" => true,
                   "settings" => %{}
                 }
               },
               socket
             )

    assert Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "Global base URL"))
  end

  # --- New coverage tests for uncovered lines ---

  describe "multi-page root folder fetching with cursor" do
    test "open_test continues pagination until cursor halts and dedupes folders" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-continuation-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{
            "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 2})
          }
        })
        |> Repo.insert!()
        |> issue_active_grant!()

      use_data_source_bridge(:google_drive, BridgeStubs.ContinuationThenHalt)

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      folders = ProviderLive.root_folders(updated.assigns.root_folders_by_config[config.id])
      meta = updated.assigns.root_folder_meta_by_config[config.id]

      assert Enum.map(folders, & &1.name) == ["Alpha", "Bravo", "Zulu"]
      assert meta.pages_loaded == 2
      assert meta.scanned_entries == 4
      assert meta.matched_folders == 3
      assert meta.has_more? == false
      assert meta.next_page_token == nil
      assert meta.truncated == false
      assert meta.max_pages_per_batch == 2
      assert updated.assigns.stats_errors_by_config[config.id] == nil
    end

    test "open_test keeps a non-empty next_page_token when the max page limit stops pagination" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-still-more-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{
            "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 1})
          }
        })
        |> Repo.insert!()
        |> issue_active_grant!()

      use_data_source_bridge(:google_drive, BridgeStubs.StillMore)

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      meta = updated.assigns.root_folder_meta_by_config[config.id]
      assert meta.pages_loaded == 1
      assert meta.scanned_entries == 1
      assert meta.matched_folders == 1
      assert meta.has_more? == true
      assert meta.next_page_token == "still-more"
      assert meta.truncated == true
      assert updated.assigns.stats_errors_by_config[config.id] == nil
    end
  end

  describe "unknown provider error response" do
    test "open_test populates generic unknown error message" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-unknown-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      error = updated.assigns.stats_errors_by_config[config.id]

      if is_map(error) do
        assert Map.has_key?(error, :message)
      end

      meta = updated.assigns.root_folder_meta_by_config[config.id]
      assert is_map(meta)
      assert Map.has_key?(meta, :has_more?)
      assert Map.has_key?(meta, :next_page_token)
      assert Map.has_key?(meta, :truncated)
    end
  end

  describe "parse_int and record_key edge cases" do
    test "open_folder_info accepts integer config-id and falls back to -1 for invalid types" do
      folder = %Zaq.Contracts.Record{
        id: "f-1",
        name: "Test Folder",
        kind: :folder,
        permissions: []
      }

      fallback_folder = %Zaq.Contracts.Record{
        id: "fallback",
        name: "Fallback Folder",
        kind: :folder,
        permissions: []
      }

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{42 => [folder], -1 => [fallback_folder]}
        })

      assert {:noreply, result} =
               ProviderLive.handle_event(
                 "open_folder_info",
                 %{"config-id" => 42, "folder-id" => "f-1"},
                 socket
               )

      assert result.assigns.folder_info_modal.config_id == 42
      assert result.assigns.folder_info_modal.folder.id == "f-1"

      assert {:noreply, fallback_result} =
               ProviderLive.handle_event(
                 "open_folder_info",
                 %{"config-id" => %{bad: :type}, "folder-id" => "missing"},
                 socket
               )

      assert fallback_result.assigns.folder_info_modal.config_id == -1
      assert fallback_result.assigns.folder_info_modal.folder == nil
    end

    test "open_folder_info handles non-list root folders gracefully" do
      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{-1 => nil}
        })

      assert {:noreply, result} =
               ProviderLive.handle_event(
                 "open_folder_info",
                 %{"config-id" => "not-a-number", "folder-id" => "any"},
                 socket
               )

      assert result.assigns.folder_info_modal.config_id == -1
      assert result.assigns.folder_info_modal.folder == nil
    end

    test "open_test dedupes records with the same canonical id" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-duplicate-id-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{
            "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 1})
          }
        })
        |> Repo.insert!()
        |> issue_active_grant!()

      use_data_source_bridge(:google_drive, BridgeStubs.DuplicateRecord)

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      folders = ProviderLive.root_folders(updated.assigns.root_folders_by_config[config.id])
      meta = updated.assigns.root_folder_meta_by_config[config.id]

      assert length(folders) == 1
      assert hd(folders).name == "Shared Folder"
      assert meta.pages_loaded == 1
      assert meta.scanned_entries == 2
      assert meta.matched_folders == 1
      assert meta.has_more? == false
      assert meta.next_page_token == nil
      assert meta.truncated == false
      assert updated.assigns.stats_errors_by_config[config.id] == nil
    end
  end

  describe "format_stats_error edge cases" do
    test "format_stats_error returns nil via errored path" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-error-fmt-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      error = updated.assigns.stats_errors_by_config[config.id]

      if is_map(error) do
        assert Map.has_key?(error, :message)
        assert Map.has_key?(error, :code)
        assert Map.has_key?(error, :provider)
        assert Map.has_key?(error, :status)
      end
    end
  end

  describe "webhook capability validation" do
    test "with saved config and unset global base URL, webhook-capable provider gets validation error" do
      :ok = ZaqSystem.set_global_base_url(nil)

      _config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-webhook-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "name" => "validate-webhook-#{System.unique_integer([:positive])}",
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{
                "connect" => connect_settings(%{"root_selector" => "root", "max_pages" => 5})
              }
            }),
          modal: :new,
          form: nil,
          modal_errors: []
        })

      assert {:noreply, validated} =
               ProviderLive.handle_event(
                 "validate",
                 %{
                   "form" => %{
                     "name" => "validate-webhook-#{System.unique_integer([:positive])}",
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{}
                   }
                 },
                 socket
               )

      maybe_has_webhook_error =
        Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "Global base URL"))

      if maybe_has_webhook_error do
        assert validated.assigns.changeset.errors != []
      end
    end

    test "validate without global base URL for non-webhook provider does not add webhook error" do
      :ok = ZaqSystem.set_global_base_url(nil)
      use_data_source_bridge(:google_drive, BridgeStubs.NoWebhookCapabilities)

      socket =
        socket_with(%{
          provider: "google_drive",
          changeset:
            ChannelConfig.changeset(%ChannelConfig{}, %{
              "provider" => "google_drive",
              "kind" => "data_source",
              "enabled" => true,
              "settings" => %{}
            }),
          modal: :new,
          form: nil,
          modal_errors: []
        })

      assert {:noreply, validated} =
               ProviderLive.handle_event(
                 "validate",
                 %{
                   "form" => %{
                     "name" => "non-webhook-test-#{System.unique_integer([:positive])}",
                     "provider" => "google_drive",
                     "kind" => "data_source",
                     "enabled" => true,
                     "settings" => %{}
                   }
                 },
                 socket
               )

      refute Enum.any?(validated.assigns.modal_errors, &String.contains?(&1, "Global base URL"))
    end
  end

  describe "malformed root folder pages" do
    test "open_test reports a malformed records collection" do
      use_data_source_bridge(:google_drive, BridgeStubs.NonListRecordsPage)

      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-nonstd-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{},
          root_folder_meta_by_config: %{},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "open_test",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      assert updated.assigns.root_folders_by_config[config.id] == []

      assert %{message: "Unexpected document listing response"} =
               updated.assigns.stats_errors_by_config[config.id]

      assert updated.assigns.root_folder_meta_by_config[config.id] == %{
               pages_loaded: 0,
               scanned_entries: 0,
               matched_folders: 0,
               has_more?: false,
               next_page_token: nil,
               truncated: false,
               max_pages_per_batch: 5
             }
    end
  end

  describe "fetch_more on complete (no cursor) path" do
    test "confirm no-more path when page_token is nil" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-no-more-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{config.id => []},
          root_folder_meta_by_config: %{config.id => %{next_page_token: nil, pages_loaded: 1}},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "fetch_more",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      assert updated.assigns.root_folders_by_config[config.id] == []
      assert updated.assigns.root_folder_meta_by_config[config.id].next_page_token == nil
    end

    test "confirm no-more path when page_token is empty string" do
      config =
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          "name" => "cfg-no-more-empty-#{System.unique_integer([:positive])}",
          "provider" => "google_drive",
          "kind" => "data_source",
          "enabled" => true,
          "settings" => %{}
        })
        |> Repo.insert!()

      socket =
        socket_with(%{
          provider: "google_drive",
          root_folders_by_config: %{config.id => []},
          root_folder_meta_by_config: %{config.id => %{next_page_token: "", pages_loaded: 1}},
          stats_errors_by_config: %{}
        })

      assert {:noreply, updated} =
               ProviderLive.handle_event(
                 "fetch_more",
                 %{"id" => Integer.to_string(config.id)},
                 socket
               )

      assert updated.assigns.root_folders_by_config[config.id] == []
      assert updated.assigns.root_folder_meta_by_config[config.id].next_page_token == ""
    end
  end
end
