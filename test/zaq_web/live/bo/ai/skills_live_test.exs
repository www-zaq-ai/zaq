defmodule ZaqWeb.Live.BO.AI.SkillsLiveTest do
  use ZaqWeb.ConnCase

  import Ecto.Query
  import Mox
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Agent.MCP
  alias Zaq.Agent.Skill
  alias Zaq.Agent.Skill.Resource
  alias Zaq.Agent.Skills
  alias Zaq.Agent.Skills.Limits
  alias Zaq.Channels.DiskBridge
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Ingestion.Document
  alias Zaq.Repo
  alias ZaqWeb.Helpers.SizeFormat
  alias ZaqWeb.Live.BO.AI.SkillsLive

  setup :verify_on_exit!

  setup %{conn: conn} do
    user = super_admin_fixture(%{username: "skills-admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    stub(Zaq.NodeRouterMock, :find_node, fn _supervisor -> :services@localhost end)

    conn = init_test_session(conn, %{user_id: user.id})

    %{conn: conn}
  end

  defp create_skill!(attrs) do
    {:ok, skill} =
      %{
        body: "Instructions.",
        description: "What this skill does, and when to use it.",
        provided_tool_keys: [],
        tags: []
      }
      |> Map.merge(attrs)
      |> Skills.create_skill()

    skill
  end

  defp with_skills_live_node_router(module) do
    previous = Application.get_env(:zaq, :skills_live_node_router_module)
    Application.put_env(:zaq, :skills_live_node_router_module, module)

    on_exit(fn ->
      if previous do
        Application.put_env(:zaq, :skills_live_node_router_module, previous)
      else
        Application.delete_env(:zaq, :skills_live_node_router_module)
      end
    end)
  end

  defmodule CreateFailureRouter do
    def dispatch(event), do: %{event | response: {:error, :create_failed}}
  end

  defmodule UpdateChangesetFailureRouter do
    def dispatch(event) do
      changeset =
        %Skill{}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:name, "is invalid")

      %{event | response: {:error, changeset}}
    end
  end

  defmodule DeleteFailureRouter do
    def dispatch(event), do: %{event | response: {:error, :delete_failed}}
  end

  # Routes events to the real modules instead of stubbing them: the whole point of the
  # resource-upload tests is the LiveView → NodeRouter → Ingestion seam, so the hop under
  # test must not be faked. Only the transport is short-circuited.
  defmodule RealRouter do
    alias Zaq.Agent.Skills
    alias Zaq.Channels.Api, as: ChannelsApi
    alias Zaq.Storage.Api, as: StorageApi

    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      ChannelsApi.handle_event(event, Keyword.fetch!(opts, :action), nil)
    end

    def dispatch(%{next_hop: %{destination: :storage}, opts: opts} = event) do
      StorageApi.handle_event(event, Keyword.fetch!(opts, :action), nil)
    end

    def dispatch(%{request: %{attrs: _}, opts: opts} = event)
        when not is_map_key(event.request, :id) do
      Zaq.Agent.Api.handle_event(event, Keyword.fetch!(opts, :action), nil)
    end

    def dispatch(%{request: %{module: mod, function: fun, args: args}} = event) do
      %{event | response: apply(mod, fun, args)}
    end

    def dispatch(%{request: %{id: id, attrs: attrs}} = event) do
      response =
        case Skills.update_skill(Skills.get_skill!(id), attrs) do
          {:ok, updated} -> {:ok, %{skill: updated}}
          {:error, changeset} -> {:error, changeset}
        end

      %{event | response: response}
    end

    # `:agent_skill_deleted` carries only an id. Must stay after the `attrs` clause above —
    # map patterns match on subsets, so this one would otherwise swallow updates too.
    def dispatch(%{request: %{id: id}} = event) do
      {:ok, deleted} = Skills.delete_skill(Skills.get_skill!(id))
      %{event | response: {:ok, %{skill: deleted}}}
    end
  end

  defmodule MissingResourceRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_delete_file do
        %{event | response: {:error, :not_found}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule RecordIdOnlyUploadRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_create_file do
        record = %Zaq.Contracts.Record{
          id: "record-only-id",
          kind: :file,
          name: event.request.params["name"],
          mime_type: "text/markdown",
          size: 1
        }

        %{event | response: {:ok, %{record: record}}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule PinnedLocationRouter do
    def dispatch(%{next_hop: %{destination: :agent}, opts: opts, request: request} = event) do
      if Keyword.get(opts, :action) == :agent_skill_updated do
        if request.attrs == %{} do
          RealRouter.dispatch(event)
        else
          %{event | response: {:error, :unexpected_location_update}}
        end
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule MixedUploadRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts, request: request} = event) do
      if Keyword.get(opts, :action) == :data_source_create_file and
           get_in(request, [:params, "name"]) == "blocked.md" do
        %{event | response: {:error, :eacces}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule MalformedScopesRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_list_source_scopes do
        %{event | response: {:ok, [%{}, "invalid-scope"]}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule StaleDeleteSuccessRouter do
    def dispatch(%{next_hop: %{destination: :agent}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :agent_skill_deleted do
        %{event | response: {:ok, %{skill: nil}}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  defmodule SkillsDiskBridge do
    alias Zaq.Channels.DiskBridge

    def list_source_scopes("disk", params), do: DiskBridge.list_source_scopes(config(), params)

    def create_file("disk", params, context),
      do: DiskBridge.create_file(config(), params, context)

    def get_file("disk", params, context), do: DiskBridge.get_file(config(), params, context)

    def delete_file("disk", params, context),
      do: DiskBridge.delete_file(config(), params, context)

    def delete_file(%Zaq.Contracts.Record{} = record, context),
      do: DiskBridge.delete_file(config(), %{"file_id" => record.id}, context)

    def list_files("disk", params, context), do: DiskBridge.list_files(config(), params, context)

    defp config do
      :zaq
      |> Application.fetch_env!(:skills_live_test_disk_config)
      |> Map.put(:node_router, RealRouter)
    end
  end

  # Writes fail, reads succeed — proves a failed upload does not persist `resource_root`.
  defmodule UploadFailureRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_create_file do
        %{event | response: {:error, :eacces}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  # The data-source path is unreachable, so source-scope discovery yields an error tuple.
  defmodule IngestionDownRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_list_source_scopes do
        %{event | response: {:error, :node_down}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  # Everything works except removing resource files.
  defmodule ResourceDeleteFailureRouter do
    def dispatch(%{next_hop: %{destination: :channels}, opts: opts} = event) do
      if Keyword.get(opts, :action) == :data_source_delete_file do
        %{event | response: {:error, :eperm}}
      else
        RealRouter.dispatch(event)
      end
    end

    def dispatch(event), do: RealRouter.dispatch(event)
  end

  # Uploads succeed but persisting `resource_root` back onto the skill fails.
  defmodule SkillUpdateFailureRouter do
    def dispatch(%{next_hop: %{destination: destination}} = event)
        when destination in [:channels, :storage] do
      RealRouter.dispatch(event)
    end

    def dispatch(%{request: %{id: _, attrs: _}} = event) do
      %{event | response: {:error, :sync_failed}}
    end
  end

  defp configure_volumes(volumes) do
    previous_bridge = Application.get_env(:zaq, :skills_live_data_source_bridge_module)
    previous_config = Application.get_env(:zaq, :skills_live_test_disk_config)
    previous_storage = Application.get_env(:zaq, Zaq.Storage)
    previous_skill_resource_config = Zaq.System.get_skill_resource_config()
    base_path = System.tmp_dir!()

    Application.put_env(:zaq, Zaq.Storage, base_path: base_path, volumes: %{})

    volume_settings =
      Enum.map(volumes, fn {name, path} ->
        %{"name" => to_string(name), "path" => Path.relative_to(path, base_path)}
      end)

    config =
      if volume_settings == [] do
        %{id: nil, provider: "disk", settings: %{"volumes" => []}}
      else
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          name: "Skills Disk",
          provider: "disk",
          kind: "data_source",
          enabled: true,
          settings: %{"volumes" => volume_settings}
        })
        |> Repo.insert!()
      end

    if volume_settings == [] do
      Zaq.System.save_skill_resource_config(%{})
    else
      scope = volumes |> Map.keys() |> Enum.sort() |> List.first()

      Zaq.System.save_skill_resource_config(%{
        "provider" => "disk",
        "config_id" => config.id,
        "scope_id" => scope
      })
    end

    Application.put_env(:zaq, :skills_live_data_source_bridge_module, SkillsDiskBridge)
    Application.put_env(:zaq, :skills_live_test_disk_config, config)

    on_exit(fn ->
      restore_env(:skills_live_data_source_bridge_module, previous_bridge)
      restore_env(:skills_live_test_disk_config, previous_config)
      restore_env(Zaq.Storage, previous_storage)
      Zaq.System.save_skill_resource_config(previous_skill_resource_config)
    end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:zaq, key)
  defp restore_env(key, value), do: Application.put_env(:zaq, key, value)

  defp tmp_volume(name) do
    path =
      Path.join(
        System.tmp_dir!(),
        "skill_resources_#{name}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp open_skill(view, skill) do
    view |> element("[phx-click='select_skill'][phx-value-id='#{skill.id}']") |> render_click()
  end

  describe "skill resources — volume gate" do
    test "opens uploads for a pinned location without global configuration", %{conn: conn} do
      volume = tmp_volume("pinned_gate")
      configure_volumes(%{"documents" => volume})
      config = Application.fetch_env!(:zaq, :skills_live_test_disk_config)
      Zaq.System.save_skill_resource_config(%{})
      with_skills_live_node_router(RealRouter)

      skill =
        create_skill!(%{
          name: "renamed-pinned",
          resource_provider: "disk",
          resource_config_id: config.id,
          resource_scope_id: "documents",
          resource_root: "original-root"
        })

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      assert has_element?(view, "#add-resource-button:not([disabled])")
      upload_resource!(view, "pinned.md")

      assert File.exists?(Path.join(volume, "original-root/pinned.md"))
      refute File.exists?(Path.join(volume, "renamed-pinned/pinned.md"))
      refute has_element?(view, "#no-volume-modal")
    end

    test "uses resource configuration added after mount", %{conn: conn} do
      volume = tmp_volume("configured_after_mount")
      configure_volumes(%{"documents" => volume})
      config = Zaq.System.get_skill_resource_config()
      Zaq.System.save_skill_resource_config(%{})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      Zaq.System.save_skill_resource_config(config)
      fill_new_skill(view, "configured-later")

      assert has_element?(view, "#add-resource-button:not([disabled])")
      stage_resource!(view, "later.md")
      submit_new_skill(view, "configured-later")

      assert File.exists?(Path.join(volume, "configured-later/later.md"))
      refute has_element?(view, "#no-volume-modal")
    end

    test "configuration removed after mount disables uploads but not skill creation", %{
      conn: conn
    } do
      configure_volumes(%{"documents" => tmp_volume("removed_after_mount")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      Zaq.System.save_skill_resource_config(%{})
      fill_new_skill(view, "removed-config")

      assert has_element?(view, "#add-resource-button[disabled]")
      render_click(view, "open_resource_upload", %{})
      refute has_element?(view, "#skill-resource-form")
      refute has_element?(view, "#no-volume-modal")
      assert submit_new_skill(view, "removed-config") =~ "Skill created"
      assert [%Skill{name: "removed-config"}] = Skills.search_skills(%{q: "removed-config"})
    end

    test "gates uploads when skill resource storage is not configured", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("malformed_scopes")})
      Zaq.System.save_skill_resource_config(%{})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "malformed-scopes"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      assert has_element?(view, "#add-resource-button[disabled]")
      assert render(view) =~ "Connect a Skills resource folder in System Config to add resources."
      refute has_element?(view, "#skill-resource-form")
    end

    test "shows the connect-a-volume popup and no upload form when no volume is configured",
         %{conn: conn} do
      configure_volumes(%{})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "gated-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      assert has_element?(view, "#add-resource-button[disabled]")
      assert render(view) =~ "Connect a Skills resource folder in System Config to add resources."
      refute has_element?(view, "#skill-resource-form")
    end

    test "does not open the no-volume popup when resources are not configured", %{conn: conn} do
      configure_volumes(%{})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "gated-close"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      refute has_element?(view, "#no-volume-modal")
    end

    test "opens the upload modal when a volume is connected", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("gate_ok")})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "gate-ok"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      html = view |> element("#add-resource-button") |> render_click()

      assert has_element?(view, "#skill-resource-form")
      refute has_element?(view, "#no-volume-modal")
      assert html =~ "gate-ok"
    end
  end

  describe "skill resources — upload" do
    test "renders DB-backed resource entries", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("string_records")})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "string-records"})

      {:ok, _resource} =
        Skills.upsert_skill_resource(skill, %{
          provider_resource_id: "doc-1",
          name: "kept.md",
          resource_type: "reference",
          size: 4
        })

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      html = render(view)
      assert html =~ "kept.md"
    end

    test "keeps the modal open and persists only successful mixed uploads", %{conn: conn} do
      volume = tmp_volume("mixed_edit")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(MixedUploadRouter)
      skill = create_skill!(%{name: "mixed-edit"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      saved_upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "saved.md", content: "kept", type: "text/markdown"}
        ])

      blocked_upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "blocked.md", content: "nope", type: "text/markdown"}
        ])

      assert render_upload(saved_upload, "saved.md")
      assert render_upload(blocked_upload, "blocked.md")
      html = view |> form("#skill-resource-form") |> render_submit()

      assert html =~ "1 resource(s) added. 1 failed."
      assert has_element?(view, "#skill-resource-modal")
      assert File.exists?(Path.join(volume, "mixed-edit/saved.md"))
      refute File.exists?(Path.join(volume, "mixed-edit/blocked.md"))
      assert Skills.get_skill!(skill.id).resource_root == "mixed-edit"
    end

    test "direct resource handlers preserve an idle socket" do
      {:ok, socket} = SkillsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

      assert {:noreply, socket} =
               SkillsLive.handle_event(
                 "validate_skill_resource",
                 %{"resource_type" => "asset"},
                 socket
               )

      assert socket.assigns.resource_type == "asset"
      assert {:noreply, ^socket} = SkillsLive.handle_event("upload_skill_resource", %{}, socket)
      assert {:noreply, ^socket} = SkillsLive.handle_event("remove_resource", %{}, socket)
      assert {:noreply, ^socket} = SkillsLive.handle_event("open_resource_upload", %{}, socket)
    end

    test "submitting an edit modal with no entries leaves it open without a toast", %{conn: conn} do
      volume = tmp_volume("empty_edit")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "empty-edit"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()
      render_submit(view, "upload_skill_resource", %{})

      assert has_element?(view, "#skill-resource-modal")
      refute has_element?(view, "#resource-upload-toast")
      refute File.exists?(Path.join(volume, "empty-edit"))
    end

    test "writes the file under {name}/ and persists resource_root",
         %{conn: conn} do
      volume = tmp_volume("upload")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "pricing-faq"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "prices.md", content: "# Prices", type: "text/markdown"}
        ])

      assert render_upload(upload, "prices.md")
      view |> form("#skill-resource-form") |> render_submit()

      assert File.exists?(Path.join(volume, "pricing-faq/prices.md"))
      assert Skills.get_skill!(skill.id).resource_root == "pricing-faq"
    end

    test "classifies uploaded resources and shows the type cue", %{conn: conn} do
      volume = tmp_volume("typed_upload")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "typed-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      html = view |> element("#add-resource-button") |> render_click()

      assert html =~ "Resource type"
      assert html =~ "Additional information the agent should know."

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "template.md", content: "Template", type: "text/markdown"}
        ])

      assert render_upload(upload, "template.md")

      html =
        view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_submit()

      skill = Skills.get_skill!(skill.id)

      assert File.exists?(Path.join(volume, "typed-skill/template.md"))
      assert [%{name: "template.md", resource_type: "asset"}] = Skills.list_skill_resources(skill)
      assert html =~ "Asset"
    end

    test "lists the uploaded file in the resources panel", %{conn: conn} do
      volume = tmp_volume("listing")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "listing-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "notes.md", content: "notes", type: "text/markdown"}
        ])

      assert render_upload(upload, "notes.md")
      html = view |> form("#skill-resource-form") |> render_submit()

      assert html =~ "notes.md"
      refute has_element?(view, "#skill-resource-modal")
    end

    test "removes a persisted resource file and its DB entry", %{conn: conn} do
      volume = tmp_volume("remove_file")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "remove-file"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "obsolete.exs", content: "old", type: "text/x-elixir"}
        ])

      assert render_upload(upload, "obsolete.exs")
      view |> form("#skill-resource-form", %{"resource_type" => "script"}) |> render_submit()

      path = Path.join(volume, "remove-file/obsolete.exs")
      assert File.exists?(path)

      assert [%{name: "obsolete.exs", resource_type: "script"}] =
               skill.id |> Skills.get_skill!() |> Skills.list_skill_resources()

      html = view |> element("#remove-resource-obsolete-exs") |> render_click()

      refute File.exists?(path)
      refute html =~ "obsolete.exs"
      assert [] = skill.id |> Skills.get_skill!() |> Skills.list_skill_resources()
    end

    test "keeps a persisted resource when provider removal fails", %{conn: conn} do
      volume = tmp_volume("remove_fail")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(ResourceDeleteFailureRouter)
      skill = create_skill!(%{name: "remove-fail"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "kept.md", content: "old", type: "text/markdown"}
        ])

      assert render_upload(upload, "kept.md")
      view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_submit()

      path = Path.join(volume, "remove-fail/kept.md")
      assert File.exists?(path)

      html = view |> element("#remove-resource-kept-md") |> render_click()

      assert File.exists?(path)
      assert html =~ "Resource could not be removed"
      assert html =~ "kept.md"

      assert [%{name: "kept.md", resource_type: "asset"}] =
               skill.id |> Skills.get_skill!() |> Skills.list_skill_resources()
    end

    test "removing an already-missing provider file preserves its manifest row", %{conn: conn} do
      volume = tmp_volume("remove_missing")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "remove-missing"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "obsolete.exs", content: "old", type: "text/x-elixir"}
        ])

      assert render_upload(upload, "obsolete.exs")
      view |> form("#skill-resource-form", %{"resource_type" => "script"}) |> render_submit()

      path = Path.join(volume, "remove-missing/obsolete.exs")
      assert File.exists?(path)
      [resource] = Skills.list_skill_resources(Skills.get_skill!(skill.id))
      resource_id = resource.id
      assert resource.name == "obsolete.exs"

      File.rm!(path)
      html = view |> element("#remove-resource-obsolete-exs") |> render_click()

      assert html =~ "Resource could not be removed"
      refute html =~ "Resource already removed"
      assert Skills.get_skill!(skill.id).id == skill.id
      assert [%{id: ^resource_id, name: "obsolete.exs"}] = Skills.list_skill_resources(skill)
      assert has_element?(view, "#remove-resource-obsolete-exs")
    end

    test "writes into the globally configured resource location", %{conn: conn} do
      documents = tmp_volume("multi_docs")
      archives = tmp_volume("multi_arch")
      configure_volumes(%{"documents" => documents, "archives" => archives})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "multi-vol"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "picked.md", content: "picked", type: "text/markdown"}
        ])

      assert render_upload(upload, "picked.md")
      view |> form("#skill-resource-form") |> render_submit()

      assert File.exists?(Path.join(archives, "multi-vol/picked.md"))
      refute File.exists?(Path.join(documents, "multi-vol/picked.md"))
    end

    test "preserves a pinned resource location after upload", %{conn: conn} do
      documents = tmp_volume("pinned_docs")
      archives = tmp_volume("pinned_archives")
      configure_volumes(%{"documents" => documents, "archives" => archives})
      with_skills_live_node_router(PinnedLocationRouter)

      config = Application.fetch_env!(:zaq, :skills_live_test_disk_config)

      attrs = %{
        resource_provider: "disk",
        resource_config_id: config.id,
        resource_scope_id: "archives",
        resource_folder_id: nil,
        resource_folder_path: "pinned",
        resource_root: "pinned-root"
      }

      skill = create_skill!(Map.merge(%{name: "pinned-location"}, attrs))

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      global_config = Zaq.System.get_skill_resource_config()
      Zaq.System.save_skill_resource_config(%{global_config | scope_id: "documents"})
      open_skill(view, skill)
      upload_resource!(view, "pinned.md")

      persisted = Skills.get_skill!(skill.id)
      assert Map.take(persisted, Map.keys(attrs)) == attrs
      assert File.exists?(Path.join(archives, "pinned/pinned-root/pinned.md"))
      refute File.exists?(Path.join(documents, "pinned/pinned-root/pinned.md"))
    end

    test "persists the plain record id when upload has no provider attribute", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("record_id_only")})
      with_skills_live_node_router(RecordIdOnlyUploadRouter)
      skill = create_skill!(%{name: "record-id-only"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "plain-id.md")

      assert [%{provider_resource_id: "record-only-id"}] = Skills.list_skill_resources(skill)
    end

    test "writes into the selected folder inside the configured volume", %{conn: conn} do
      documents = tmp_volume("folder_docs")
      archives = tmp_volume("folder_arch")
      configure_volumes(%{"documents" => documents, "archives" => archives})
      with_skills_live_node_router(RealRouter)

      Zaq.System.save_skill_resource_config(%{
        "provider" => "disk",
        "config_id" => Application.fetch_env!(:zaq, :skills_live_test_disk_config).id,
        "scope_id" => "archives",
        "folder_path" => "docs"
      })

      skill = create_skill!(%{name: "folder-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "inside.md", content: "inside", type: "text/markdown"}
        ])

      assert render_upload(upload, "inside.md")
      view |> form("#skill-resource-form") |> render_submit()

      assert File.exists?(Path.join(archives, "docs/folder-skill/inside.md"))

      refute File.exists?(Path.join(documents, "docs/folder-skill/inside.md"))
    end

    test "a renamed skill keeps writing to its original resource_root", %{conn: conn} do
      volume = tmp_volume("rename")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "original-name"})
      {:ok, _} = Skills.update_skill(skill, %{resource_root: "original-name"})
      {:ok, renamed} = Skills.update_skill(Skills.get_skill!(skill.id), %{name: "new-name"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, renamed)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "after-rename.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "after-rename.md")
      view |> form("#skill-resource-form") |> render_submit()

      # The sticky root wins — files already uploaded under the old name are not orphaned.
      assert File.exists?(Path.join(volume, "original-name/after-rename.md"))

      refute File.exists?(Path.join(volume, "new-name/after-rename.md"))
    end

    test "reports an upload failure and does not persist resource_root", %{conn: conn} do
      volume = tmp_volume("failure")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(UploadFailureRouter)
      skill = create_skill!(%{name: "failing-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "nope.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "nope.md")
      html = view |> form("#skill-resource-form") |> render_submit()

      assert html =~ "Upload failed"
      assert has_element?(view, "#skill-resource-modal")
      assert Skills.get_skill!(skill.id).resource_root == nil
    end

    test "reports the result in the overlay toast, not the BOLayout flash", %{conn: conn} do
      volume = tmp_volume("toast")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "toast-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "seen.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "seen.md")
      view |> form("#skill-resource-form") |> render_submit()

      # The drawer is open, so an inline BOLayout banner would render behind it. The toast
      # outranks the overlay — assert the message lands there and nowhere else.
      assert has_element?(view, "#resource-upload-toast", "1 resource(s) added.")
      refute has_element?(view, "#flash-info")
    end

    test "dismissing the toast clears it", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("toast_dismiss")})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "dismiss-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "gone.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "gone.md")
      view |> form("#skill-resource-form") |> render_submit()
      assert has_element?(view, "#resource-upload-toast")

      render_click(view, "dismiss_upload_toast", %{})

      refute has_element?(view, "#resource-upload-toast")
    end

    test "cancelling a queued entry removes it before submit", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("cancel")})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "cancel-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "discard.md", content: "x", type: "text/markdown"}
        ])

      render_upload(upload, "discard.md", 1)
      ref = upload.entries |> hd() |> Map.get("ref")

      render_hook(view, "cancel_skill_resource", %{"ref" => ref})

      # Assert on the upload config rather than the HTML: the filename also appears in
      # the live_file_input's own data attributes, so markup is not a reliable signal.
      state = :sys.get_state(view.pid)
      assert state.socket.assigns.uploads.skill_resources.entries == []
    end

    for event <- ["cancel_skill_resource", "remove_resource"] do
      @cancel_event event
      test "#{event} removes a staged resource and its type before saving", %{conn: conn} do
        volume = tmp_volume("cancel_staged")
        configure_volumes(%{"documents" => volume})
        with_skills_live_node_router(RealRouter)

        {:ok, view, _html} = live(conn, ~p"/bo/skills")
        fill_new_skill(view, "cancel-staged")
        stage_resource!(view, "discard.md", "asset")

        state = :sys.get_state(view.pid)
        [entry] = state.socket.assigns.uploads.skill_resources.entries
        assert state.socket.assigns.staged_resource_types[entry.ref] == "asset"

        render_click(view, @cancel_event, %{"ref" => entry.ref})

        state = :sys.get_state(view.pid)
        assert state.socket.assigns.staged_resource_types == %{}
        refute render(view) =~ "discard.md"
        assert submit_new_skill(view, "cancel-staged") =~ "Skill created"
        [skill] = Skills.search_skills(%{q: "cancel-staged"})
        assert Skills.list_skill_resources(skill) == []
        refute File.exists?(Path.join(volume, "cancel-staged/discard.md"))
      end
    end
  end

  describe "skill resources — degraded ingestion" do
    test "treats missing resource config as no volumes, without crashing", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("down")})
      Zaq.System.save_skill_resource_config(%{})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "down-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      assert has_element?(view, "#add-resource-button[disabled]")
      assert render(view) =~ "Connect a Skills resource folder in System Config to add resources."
    end

    test "uses the current configured location instead of a volume picker", %{conn: conn} do
      documents = tmp_volume("current_docs")
      archives = tmp_volume("current_archives")
      configure_volumes(%{"documents" => documents, "archives" => archives})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "unknown-vol-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      config = Zaq.System.get_skill_resource_config()
      Zaq.System.save_skill_resource_config(%{config | scope_id: "documents"})
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      refute has_element?(view, "#skill-resource-modal-volume-form")

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "safe.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "safe.md")
      view |> form("#skill-resource-form") |> render_submit()

      assert File.exists?(Path.join(documents, "unknown-vol-skill/safe.md"))
      refute File.exists?(Path.join(archives, "unknown-vol-skill/safe.md"))
    end

    test "still reports the upload when persisting resource_root fails", %{conn: conn} do
      volume = tmp_volume("sync_fail")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(SkillUpdateFailureRouter)
      skill = create_skill!(%{name: "sync-fail-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "written.md", content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, "written.md")
      html = view |> form("#skill-resource-form") |> render_submit()

      # The file is on disk, so the operator must be told it succeeded even though the
      # bookkeeping write did not land.
      assert File.exists?(Path.join(volume, "sync-fail-skill/written.md"))

      assert html =~ "1 resource(s) added."
      assert Skills.get_skill!(skill.id).resource_root == nil
    end
  end

  describe "skill resources — cleanup on delete" do
    defp upload_resource!(view, filename) do
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: filename, content: "x", type: "text/markdown"}
        ])

      assert render_upload(upload, filename)
      view |> form("#skill-resource-form") |> render_submit()
    end

    test "removes the skill's resource files from the configured provider", %{conn: conn} do
      volume = tmp_volume("delete_res")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "doomed-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "doomed.md")

      resource_file = Path.join(volume, "doomed-skill/doomed.md")
      assert File.exists?(resource_file)

      view |> element("#delete-skill-button") |> render_click()

      refute File.exists?(resource_file)
      assert Skills.get_skill(skill.id) == nil
    end

    test "does not create ingestion document rows for skill resources", %{conn: conn} do
      volume = tmp_volume("delete_docs")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "tracked-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "tracked.md")

      assert Repo.aggregate(
               from(d in Document, where: like(d.source, "%tracked-skill%")),
               :count
             ) == 0

      view |> element("#delete-skill-button") |> render_click()

      assert Repo.aggregate(
               from(d in Document, where: like(d.source, "%tracked-skill%")),
               :count
             ) == 0
    end

    test "deletes a skill that never had resources without erroring", %{conn: conn} do
      volume = tmp_volume("delete_none")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "bare-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      html = view |> element("#delete-skill-button") |> render_click()

      # No directory was ever created — the existence check must make this a no-op, not
      # a surfaced `{:error, :not_a_directory}`.
      assert html =~ "Skill deleted"
      refute html =~ "resources could not be removed"
      assert Skills.get_skill(skill.id) == nil
    end

    test "finds and removes resources on a non-default volume", %{conn: conn} do
      documents = tmp_volume("sweep_docs")
      archives = tmp_volume("sweep_arch")
      configure_volumes(%{"documents" => documents, "archives" => archives})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "swept-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "swept.md")

      archived_file = Path.join(archives, "swept-skill/swept.md")
      assert File.exists?(archived_file)

      view |> element("#delete-skill-button") |> render_click()

      refute File.exists?(archived_file)
    end

    test "removes the original directory for a renamed skill", %{conn: conn} do
      volume = tmp_volume("delete_rename")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "before-rename"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "kept.md")

      {:ok, _} = Skills.update_skill(Skills.get_skill!(skill.id), %{name: "after-rename"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      view |> element("#delete-skill-button") |> render_click()

      # The sticky resource_root, not the current name, decides what gets removed.
      refute File.exists?(Path.join(volume, "before-rename/kept.md"))
    end

    test "still deletes the skill when resource cleanup fails, and says so", %{conn: conn} do
      volume = tmp_volume("delete_fail")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "cleanup-fail"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)
      upload_resource!(view, "stuck.md")

      with_skills_live_node_router(ResourceDeleteFailureRouter)

      html = view |> element("#delete-skill-button") |> render_click()

      # The record deletion is the user's intent and already succeeded; orphaned files are
      # recoverable from the storage browser, so warn rather than pretend it all worked.
      assert html =~ "resources could not be removed"
      assert Skills.get_skill(skill.id) == nil
    end

    test "deletes a skill when its provider resource is already missing", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("delete_missing")})
      with_skills_live_node_router(MissingResourceRouter)
      skill = create_skill!(%{name: "delete-missing"})

      {:ok, resource} =
        Skills.upsert_skill_resource(skill, %{
          provider_resource_id: "missing-delete-file",
          name: "gone.md",
          resource_type: "reference",
          size: 1
        })

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      html = view |> element("#delete-skill-button") |> render_click()

      assert html =~ "Skill deleted"
      refute html =~ "resources could not be removed"
      assert Skills.get_skill(skill.id) == nil
      assert Repo.get(Resource, resource.id) == nil
    end
  end

  describe "skill resources — staged upload on a new skill" do
    defp fill_new_skill(view, name) do
      view |> element("#new-skill-button") |> render_click()

      view
      |> form("#skill-form",
        skill: %{name: name, description: "Does the thing.", body: "Do the thing."}
      )
      |> render_change()
    end

    defp stage_resource!(view, filename, resource_type \\ "reference") do
      view |> element("#add-resource-button") |> render_click()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: filename, content: "staged", type: "text/markdown"}
        ])

      assert render_upload(upload, filename)
      view |> form("#skill-resource-form", %{"resource_type" => resource_type}) |> render_submit()
    end

    defp submit_new_skill(view, name) do
      view
      |> form("#skill-form",
        skill: %{name: name, description: "Does the thing.", body: "Do the thing."}
      )
      |> render_submit()
    end

    test "saves a new skill when resource storage is not configured", %{conn: conn} do
      configure_volumes(%{})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "no-resource-config")

      assert has_element?(view, "#add-resource-button[disabled]")

      html = submit_new_skill(view, "no-resource-config")

      assert html =~ "Skill created"

      assert %Skill{name: "no-resource-config"} =
               Skills.search_skills(%{q: "no-resource-config"}) |> hd()
    end

    test "guides resource uploads from the selected type and staged files", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("type_guidance")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "guided-skill")
      html = view |> element("#add-resource-button") |> render_click()

      assert html =~ "The skill body in Markdown, without frontmatter."
      assert html =~ "Additional information the agent should know."
      assert html =~ ~s(accept=".md,.pdf,.txt")

      html =
        view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_change()

      assert html =~ "Files the agent should use, such as templates."
      refute html =~ ~s(accept=)

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "tool.js", content: "run();", type: "application/javascript"}
        ])

      assert render_upload(upload, "tool.js")
      html = render(view)
      assert html =~ ~r/<option[^>]*value="reference"[^>]*disabled/
      assert html =~ ~r/<option[^>]*value="script"/
      refute html =~ ~r/<option[^>]*value="script"[^>]*disabled/

      html =
        view |> form("#skill-resource-form", %{"resource_type" => "script"}) |> render_change()

      assert html =~ "Executable files the agent can run."
      assert html =~ ~s(accept=".js,.lua,.rs,.ex,.exs,.py,.php,.exe")
      assert html =~ ~r/<option[^>]*value="script"[^>]*selected/

      state = :sys.get_state(view.pid)
      [entry] = state.socket.assigns.uploads.skill_resources.entries
      view |> element("#remove-pending-resource-#{entry.ref}") |> render_click()
      assert has_element?(view, "#skill-resource-type option[value='reference']:not([disabled])")
    end

    test "accepts files according to the selected resource type", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("accept_gate")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "picky-skill")
      view |> element("#add-resource-button") |> render_click()

      for filename <- ~w(notes.md notes.pdf notes.txt) do
        upload =
          file_input(view, "#skill-resource-form", :skill_resources, [
            %{name: filename, content: "ok", type: "application/octet-stream"}
          ])

        assert render_upload(upload, filename)
      end

      state = :sys.get_state(view.pid)

      Enum.each(state.socket.assigns.uploads.skill_resources.entries, fn entry ->
        view |> element("#remove-pending-resource-#{entry.ref}") |> render_click()
      end)

      view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_change()

      for filename <- ~w(sheet.xlsx image.png template) do
        upload =
          file_input(view, "#skill-resource-form", :skill_resources, [
            %{name: filename, content: "ok", type: "application/octet-stream"}
          ])

        assert render_upload(upload, filename)
      end

      state = :sys.get_state(view.pid)

      Enum.each(state.socket.assigns.uploads.skill_resources.entries, fn entry ->
        view |> element("#remove-pending-resource-#{entry.ref}") |> render_click()
      end)

      view |> form("#skill-resource-form", %{"resource_type" => "script"}) |> render_change()

      for filename <- ~w(run.js run.lua run.rs run.ex run.exs run.py run.php run.exe) do
        upload =
          file_input(view, "#skill-resource-form", :skill_resources, [
            %{name: filename, content: "ok", type: "application/octet-stream"}
          ])

        assert render_upload(upload, filename)
      end

      state = :sys.get_state(view.pid)

      Enum.each(state.socket.assigns.uploads.skill_resources.entries, fn entry ->
        view |> element("#remove-pending-resource-#{entry.ref}") |> render_click()
      end)

      # Unsupported for scripts and only classifiable as assets.
      for filename <- ~w(sheet.xlsx executable) do
        view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_change()

        upload =
          file_input(view, "#skill-resource-form", :skill_resources, [
            %{name: filename, content: "no", type: "application/octet-stream"}
          ])

        assert render_upload(upload, filename)

        html =
          view |> form("#skill-resource-form", %{"resource_type" => "script"}) |> render_submit()

        assert html =~ "Resource type does not match the selected file(s)."
      end
    end

    test "refuses a file over the resource size cap", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("size_gate")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "heavy-skill")
      view |> element("#add-resource-button") |> render_click()

      # Nothing upstream caps a resource read — Jido's `load_resource/2` is an uncapped
      # `File.read/1` — so the ceiling is ours and it has to bite at upload time.
      cap = Limits.get(:resource_max_bytes)

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "huge.md", content: String.duplicate("x", cap + 1), type: "text/markdown"}
        ])

      assert {:error, errors} = render_upload(upload, "huge.md")
      assert Enum.all?(errors, &match?([_ref, :too_large], &1))
    end

    test "advertises the enforced cap in the dropzone hint", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("hint")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "hinted-skill")
      html = view |> element("#add-resource-button") |> render_click()

      # The hint is derived from the same limit `allow_upload/3` uses, so it cannot promise
      # a cap the server will not honour.
      expected = SizeFormat.format_size(Limits.get(:resource_max_bytes))
      assert html =~ ".md .pdf .txt"
      assert html =~ "max #{expected}"
    end

    test "closing the upload modal clears queued files and resets type restrictions", %{
      conn: conn
    } do
      configure_volumes(%{"documents" => tmp_volume("close_reset")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "close-reset")
      view |> element("#add-resource-button") |> render_click()
      view |> form("#skill-resource-form", %{"resource_type" => "asset"}) |> render_change()

      upload =
        file_input(view, "#skill-resource-form", :skill_resources, [
          %{name: "tool.js", content: "run();", type: "application/javascript"}
        ])

      assert render_upload(upload, "tool.js")
      assert render(view) =~ ~r/<option[^>]*value="reference"[^>]*disabled/

      view |> element("#skill-resource-modal button", "Cancel") |> render_click()
      html = view |> element("#add-resource-button") |> render_click()

      assert html =~ ~r/<option[^>]*value="reference"/
      refute html =~ ~r/<option[^>]*value="reference"[^>]*disabled/
      assert html =~ ~s(accept=".md,.pdf,.txt")
    end

    test "hides the button until a name is typed", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("name_gate")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      view |> element("#new-skill-button") |> render_click()

      refute has_element?(view, "#add-resource-button")

      fill_new_skill(view, "named-skill")

      # The destination is derivable from the name alone, so the action is real now.
      assert has_element?(view, "#add-resource-button")
    end

    test "keeps the button hidden when the name is only whitespace", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("blank_name")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "   ")

      refute has_element?(view, "#add-resource-button")
    end

    test "stages the file without writing to the volume before save", %{conn: conn} do
      volume = tmp_volume("staged")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "staged-skill")
      stage_resource!(view, "later.md")

      # Nothing is on the volume yet — the skill does not exist, so neither does its home.
      refute File.exists?(Path.join(volume, "staged-skill"))

      state = :sys.get_state(view.pid)
      assert length(state.socket.assigns.uploads.skill_resources.entries) == 1
    end

    test "shows a staged file as pending in the resources panel", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("staged_panel")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "pending-skill")
      html = stage_resource!(view, "pending.md", "script")

      assert html =~ "pending.md"
      assert html =~ "Pending"
      assert html =~ "Script"
    end

    test "removes a staged file before saving the skill", %{conn: conn} do
      volume = tmp_volume("staged_remove")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "pending-remove")
      stage_resource!(view, "discard.md", "asset")

      state = :sys.get_state(view.pid)
      [entry] = state.socket.assigns.uploads.skill_resources.entries

      view |> element("#remove-pending-resource-#{entry.ref}") |> render_click()
      submit_new_skill(view, "pending-remove")

      html = render(view)
      refute html =~ "discard.md"
      refute File.exists?(Path.join(volume, "pending-remove/discard.md"))
      assert Skills.search_skills(%{q: "pending-remove"}) |> hd() |> Map.get(:metadata) == %{}
    end

    test "writes staged files to the real destination when the skill is saved", %{conn: conn} do
      volume = tmp_volume("staged_save")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "saved-with-res")
      stage_resource!(view, "arrived.md", "asset")

      submit_new_skill(view, "saved-with-res")

      assert File.exists?(Path.join(volume, "saved-with-res/arrived.md"))

      skill = Skills.search_skills(%{q: "saved-with-res", tags: []}) |> hd()
      assert skill.resource_root == "saved-with-res"
      assert [%{name: "arrived.md", resource_type: "asset"}] = Skills.list_skill_resources(skill)
    end

    test "reports mixed staged uploads and saves only the successful file", %{conn: conn} do
      volume = tmp_volume("staged_mixed")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(MixedUploadRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "staged-mixed")
      stage_resource!(view, "saved.md")
      stage_resource!(view, "blocked.md")

      html = submit_new_skill(view, "staged-mixed")

      assert html =~ "Skill created with 1 resource(s). 1 could not be uploaded."
      refute has_element?(view, "#skill-form-drawer")
      assert File.exists?(Path.join(volume, "staged-mixed/saved.md"))
      refute File.exists?(Path.join(volume, "staged-mixed/blocked.md"))
      assert [skill] = Skills.search_skills(%{q: "staged-mixed", tags: []})
      assert skill.resource_root == "staged-mixed"
    end

    test "uses the name as saved, not the name at staging time", %{conn: conn} do
      volume = tmp_volume("staged_rename")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "first-name")
      stage_resource!(view, "moved.md")

      # Renamed before saving — the destination is computed from the created record.
      submit_new_skill(view, "final-name")

      assert File.exists?(Path.join(volume, "final-name/moved.md"))
      refute File.exists?(Path.join(volume, "first-name"))
    end

    test "keeps files staged when the save fails validation", %{conn: conn} do
      volume = tmp_volume("staged_invalid")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "valid-name")
      stage_resource!(view, "held.md")

      # Uppercase is rejected by the Open Agent Skills name format.
      submit_new_skill(view, "Not A Valid Name")

      refute File.exists?(Path.join(volume, "failed-skill"))

      state = :sys.get_state(view.pid)
      assert length(state.socket.assigns.uploads.skill_resources.entries) == 1
    end

    test "does not leak a staged file into a different skill selected afterwards",
         %{conn: conn} do
      volume = tmp_volume("staged_leak")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)
      other = create_skill!(%{name: "innocent-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "abandoned-skill")
      stage_resource!(view, "orphan.md")

      # Walk away from the new skill by selecting an existing one, then upload there.
      open_skill(view, other)
      upload_resource!(view, "legit.md")

      innocent_dir = Path.join(volume, "innocent-skill")
      assert File.exists?(Path.join(innocent_dir, "legit.md"))

      # The entry staged for the abandoned skill must not ride along into this one.
      refute File.exists?(Path.join(innocent_dir, "orphan.md"))
      refute File.exists?(Path.join(volume, "abandoned-skill"))
    end

    test "does not leak a staged file into a second new skill", %{conn: conn} do
      volume = tmp_volume("staged_leak_new")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "first-attempt")
      stage_resource!(view, "orphan.md")

      # Starting over must not carry the previous attempt's file into the new one.
      fill_new_skill(view, "second-attempt")
      submit_new_skill(view, "second-attempt")

      refute File.exists?(Path.join(volume, "second-attempt/orphan.md"))
    end

    test "drops staged files when the form is cancelled", %{conn: conn} do
      volume = tmp_volume("staged_cancel")
      configure_volumes(%{"documents" => volume})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      fill_new_skill(view, "abandoned-skill")
      stage_resource!(view, "gone.md")

      view |> element("#close-skill-detail") |> render_click()

      state = :sys.get_state(view.pid)
      assert state.socket.assigns.uploads.skill_resources.entries == []
      refute File.exists?(Path.join(volume, "abandoned-skill"))
    end
  end

  describe "skill resources — panel placement" do
    test "hides the add-resource button while creating a new skill", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("new_mode")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      html = view |> element("#new-skill-button") |> render_click()

      # No name yet means no destination path, so the control is absent rather than
      # disabled — a disabled button reads as "temporarily off", which is misleading here.
      refute has_element?(view, "#add-resource-button")
      assert html =~ "Name the skill to add resources"
    end

    test "shows the add-resource button once the skill is saved", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("after_save")})
      with_skills_live_node_router(RealRouter)
      skill = create_skill!(%{name: "saved-skill"})

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      open_skill(view, skill)

      assert has_element?(view, "#add-resource-button")
    end

    test "the upload event is a no-op in :new mode", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("new_noop")})
      with_skills_live_node_router(RealRouter)

      {:ok, view, _html} = live(conn, ~p"/bo/skills")
      view |> element("#new-skill-button") |> render_click()

      # Defence in depth: the button is disabled, but the event must also refuse.
      assert render_click(view, "open_resource_upload", %{}) =~ "Skills"
      refute has_element?(view, "#skill-resource-modal")
      assert render_submit(view, "upload_skill_resource", %{}) =~ "Skills"
    end

    test "no resources panel when no skill is selected", %{conn: conn} do
      configure_volumes(%{"documents" => tmp_volume("idle")})
      with_skills_live_node_router(RealRouter)

      {:ok, _view, html} = live(conn, ~p"/bo/skills")

      refute html =~ "add-resource-button"
    end
  end

  test "renders skills page with empty state", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/bo/skills")

    assert html =~ "Skills"
    assert html =~ "Reusable instruction + tool bundles attachable to any agent"
    assert html =~ "No skills found."
    assert has_element?(view, "#new-skill-button")
    refute has_element?(view, "#skill-form-drawer")
  end

  test "lists existing skills with tags and status", %{conn: conn} do
    create_skill!(%{name: "listed-skill", tags: ["math"], description: "Does math"})
    create_skill!(%{name: "retired-skill", active: false})

    {:ok, _view, html} = live(conn, ~p"/bo/skills")

    assert html =~ "listed-skill"
    assert html =~ "Does math"
    assert html =~ "math"
    assert html =~ "retired-skill"
    assert html =~ "inactive"
  end

  test "filters skills by free text and tags", %{conn: conn} do
    create_skill!(%{name: "math-helper", tags: ["math"]})
    create_skill!(%{name: "web-search", tags: ["web"]})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    html =
      view
      |> form("#skills-filter-form", filters: %{"q" => "math", "tag" => ""})
      |> render_change()

    assert html =~ "math-helper"
    refute html =~ "web-search"

    html =
      view
      |> form("#skills-filter-form", filters: %{"q" => "", "tag" => "web"})
      |> render_change()

    assert html =~ "web-search"
    refute html =~ "math-helper"
  end

  test "creates a skill from the form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))
    assert has_element?(view, "#skill-form-drawer")

    render_click(element(view, "#add-tools-button"))
    assert has_element?(view, "#skill-tools-picker-modal")

    render_change(view, "add_tool_from_picker", %{"tool_key" => "answering.search_knowledge_base"})

    view
    |> form("#skill-form",
      skill: %{
        "name" => "created-skill",
        "description" => "From the BO",
        "body" => "Do it well.",
        "tags" => "math, Utility",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Skill created"
    refute has_element?(view, "#skill-form-drawer")

    assert [skill] = Skills.search_skills(%{q: "created-skill"})
    assert skill.provided_tool_keys == ["answering.search_knowledge_base"]
    assert skill.tags == ["math", "utility"]
  end

  test "creates a skill with allowed_tools from the form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))

    view
    |> form("#skill-form",
      skill: %{
        "name" => "oas-skill",
        "description" => "Has OAS allowed tools",
        "body" => "Do it well.",
        # Space-separated OAS tool names, distinct from the ZAQ tool picker.
        "allowed_tools" => "Read Bash create_document",
        "tags" => "",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Skill created"

    assert [skill] = Skills.search_skills(%{q: "oas-skill"})
    assert skill.allowed_tools == ["Read", "Bash", "create_document"]
    # allowed_tools is the OAS field and must NOT leak into ZAQ's provisioned tool keys.
    assert skill.provided_tool_keys == []
  end

  test "creates a skill with Agent Skills manifest metadata from the form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))

    view
    |> form("#skill-form",
      skill: %{
        "name" => "manifest-skill",
        "description" => "Has manifest fields",
        "body" => "Do it well.",
        "license" => "Apache-2.0",
        "compatibility" => "Requires documents.",
        "metadata" => "\n owner\n\n =ignored\n tier=gold\n",
        "active" => "true"
      }
    )
    |> render_submit()

    assert [skill] = Skills.search_skills(%{q: "manifest-skill"})
    assert skill.license == "Apache-2.0"
    assert skill.compatibility == "Requires documents."
    assert skill.metadata == %{"owner" => "", "tier" => "gold"}
  end

  test "shows validation errors on invalid create", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))

    html =
      view
      |> form("#skill-form",
        skill: %{
          "name" => "Bad Name",
          "description" => "What this skill does, and when to use it.",
          "body" => "b",
          "tags" => ""
        }
      )
      |> render_submit()

    assert html =~ "Invalid skill name"
    assert Skills.list_skills() == []
  end

  test "shows generic create failures from the agent router", %{conn: conn} do
    with_skills_live_node_router(CreateFailureRouter)

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#new-skill-button"))

    html =
      view
      |> form("#skill-form",
        skill: %{
          "name" => "router-create-failure",
          "description" => "What this skill does, and when to use it.",
          "body" => "Instructions.",
          "tags" => ""
        }
      )
      |> render_submit()

    assert html =~ "Failed to create skill: :create_failed"
  end

  test "edits an existing skill", %{conn: conn} do
    skill = create_skill!(%{name: "editable-skill", body: "Old."})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#skill-row-#{skill.id}"))
    assert has_element?(view, "#skill-form-drawer")
    assert render(view) =~ "Edit Skill"

    view
    |> form("#skill-form",
      skill: %{
        "name" => "editable-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "New body.",
        "tags" => "updated",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Skill saved"

    updated = Skills.get_skill!(skill.id)
    assert updated.body == "New body."
    assert updated.tags == ["updated"]
  end

  test "toggles the instructions markdown preview and renders the body", %{conn: conn} do
    skill = create_skill!(%{name: "previewable-skill", body: "# Heading\n\n- one\n- two"})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#skill-row-#{skill.id}"))

    # Editing an existing skill opens in Preview mode: markdown rendered to HTML.
    # (The textarea stays mounted in both modes; the BO layout also renders an
    # <h1> page header, so key off the markdown-rendered heading content instead
    # of the bare <h1> tag.)
    assert has_element?(view, "#skill-body-input")
    html = render(view)
    assert html =~ "Heading</h1>"
    assert html =~ "<ul>"

    # Switch to Write: rendered preview gone, textarea still present.
    html = render_click(element(view, "button[phx-value-mode='write']"))
    refute html =~ "Heading</h1>"
    assert has_element?(view, "#skill-body-input")

    # Switch back to Preview: markdown is rendered again.
    html = render_click(element(view, "button[phx-value-mode='preview']"))
    assert html =~ "Heading</h1>"
    assert html =~ "<ul>"
  end

  test "preview reflects unsaved edits via validate", %{conn: conn} do
    skill = create_skill!(%{name: "live-preview-skill", body: "Old body."})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#skill-row-#{skill.id}"))

    view
    |> form("#skill-form",
      skill: %{
        "name" => "live-preview-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "**bold draft**"
      }
    )
    |> render_change()

    html = render_click(element(view, "button[phx-value-mode='preview']"))
    assert html =~ "<strong>bold draft</strong>"
    refute html =~ "Old body."
  end

  test "preview shows a placeholder when the body is empty", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))

    html = render_click(element(view, "button[phx-value-mode='preview']"))
    assert html =~ "Nothing to preview."
  end

  test "adds and removes tools via the picker", %{conn: conn} do
    skill =
      create_skill!(%{name: "toolable", provided_tool_keys: ["answering.search_knowledge_base"]})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#skill-row-#{skill.id}"))

    assert render(view) =~ "Search knowledge base"

    render_click(element(view, "#add-tools-button"))
    assert has_element?(view, "#skill-tools-picker-modal")
    render_change(view, "add_tool_from_picker", %{"tool_key" => "data_source.get_document"})

    view
    |> element(
      "#skill-tools-picker-modal button[phx-click=remove_tool][phx-value-key='answering.search_knowledge_base']"
    )
    |> render_click()

    view
    |> form("#skill-form",
      skill: %{
        "name" => "toolable",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "tags" => "",
        "active" => "true"
      }
    )
    |> render_submit()

    assert Skills.get_skill!(skill.id).provided_tool_keys == ["data_source.get_document"]
  end

  test "tool picker closes and blank tool selection is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))
    render_click(element(view, "#add-tools-button"))
    assert has_element?(view, "#skill-tools-picker-modal")

    view
    |> element("#skill-tools-picker-modal button[phx-click='close_tools_picker']")
    |> render_click()

    refute has_element?(view, "#skill-tools-picker-modal")

    render_change(view, "add_tool_from_picker", %{"tool_key" => ""})

    view
    |> form("#skill-form",
      skill: %{
        "name" => "blank-tool-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "active" => "true"
      }
    )
    |> render_submit()

    assert Skills.get_skill!(hd(Skills.search_skills(%{q: "blank-tool-skill"})).id).provided_tool_keys ==
             []
  end

  test "adds and removes MCP endpoints via the picker", %{conn: conn} do
    {:ok, endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Skill MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))

    # picker button is enabled once endpoints exist, and the modal opens
    refute has_element?(view, "#add-mcp-button[disabled]")
    assert has_element?(view, "#add-mcp-button")

    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => to_string(endpoint.id)})
    assert has_element?(view, ~s([data-selected-mcp-endpoint-id="#{endpoint.id}"]))

    view
    |> form("#skill-form",
      skill: %{
        "name" => "mcp-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "tags" => "",
        "active" => "true"
      }
    )
    |> render_submit()

    assert render(view) =~ "Skill created"
    assert [skill] = Skills.search_skills(%{q: "mcp-skill"})
    assert skill.enabled_mcp_endpoint_ids == [endpoint.id]

    # remove it again from the selected panel and re-save
    render_click(element(view, "#skill-row-#{skill.id}"))

    view
    |> element(~s(button[phx-click="remove_mcp"][phx-value-id="#{endpoint.id}"]))
    |> render_click()

    view
    |> form("#skill-form",
      skill: %{
        "name" => "mcp-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "tags" => "",
        "active" => "true"
      }
    )
    |> render_submit()

    assert Skills.get_skill!(skill.id).enabled_mcp_endpoint_ids == []
  end

  test "MCP picker closes and ignores blank or invalid endpoint ids", %{conn: conn} do
    {:ok, _endpoint} =
      MCP.create_mcp_endpoint(%{
        name: "Ignored MCP #{System.unique_integer([:positive])}",
        type: "remote",
        status: "enabled",
        timeout_ms: 5000,
        url: "http://localhost:8000/mcp"
      })

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))
    render_click(element(view, "#add-mcp-button"))
    assert has_element?(view, "#skill-mcp-picker-modal")

    view
    |> element("#skill-mcp-picker-modal button[phx-click='close_mcp_picker']")
    |> render_click()

    refute has_element?(view, "#skill-mcp-picker-modal")

    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => ""})
    render_change(view, "add_mcp_from_picker", %{"endpoint_id" => "not-an-id"})
    refute has_element?(view, "[data-selected-mcp-endpoint-id]")

    view
    |> form("#skill-form",
      skill: %{
        "name" => "ignored-mcp-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "active" => "true"
      }
    )
    |> render_submit()

    assert [skill] = Skills.search_skills(%{q: "ignored-mcp-skill"})
    assert skill.enabled_mcp_endpoint_ids == []
  end

  test "deletes a skill", %{conn: conn} do
    skill = create_skill!(%{name: "deletable-skill"})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#skill-row-#{skill.id}"))
    render_click(element(view, "#delete-skill-button"))

    assert render(view) =~ "Skill deleted"
    assert Skills.get_skill(skill.id) == nil
  end

  test "stale skill selection shows not found", %{conn: conn} do
    skill = create_skill!(%{name: "stale-select-skill"})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    {:ok, _deleted} = Skills.delete_skill(skill)

    html = render_click(view, "select_skill", %{"id" => to_string(skill.id)})

    assert html =~ "Skill not found"
    refute has_element?(view, "#skill-form-drawer")
  end

  test "deletes a stale numeric skill id without cleanup warnings", %{conn: conn} do
    configure_volumes(%{})
    with_skills_live_node_router(StaleDeleteSuccessRouter)

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    html = render_click(view, "delete_skill", %{"id" => "999999"})

    assert html =~ "Skill deleted"
    refute html =~ "resources could not be removed"
    assert Skills.list_skills() == []
  end

  test "validation handles list tags and saving without tags defaults to empty list", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#new-skill-button"))

    html =
      render_change(view, "validate", %{
        "skill" => %{
          "name" => "list-tags-skill",
          "description" => "What this skill does, and when to use it.",
          "body" => "Instructions.",
          "tags" => ["alpha", "beta"]
        }
      })

    assert html =~ "alpha, beta"

    render_click(element(view, "#close-skill-detail"))
    render_click(element(view, "#new-skill-button"))

    view
    |> form("#skill-form",
      skill: %{
        "name" => "untagged-skill",
        "description" => "What this skill does, and when to use it.",
        "body" => "Instructions.",
        "active" => "true"
      }
    )
    |> render_submit()

    assert [skill] = Skills.search_skills(%{q: "untagged-skill"})
    assert skill.tags == []
  end

  test "invalid edit keeps the existing skill unchanged", %{conn: conn} do
    skill = create_skill!(%{name: "invalid-edit-skill", body: "Original."})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#skill-row-#{skill.id}"))

    html =
      view
      |> form("#skill-form",
        skill: %{
          "name" => "Invalid Name",
          "description" => "What this skill does, and when to use it.",
          "body" => "Changed.",
          "tags" => "",
          "active" => "true"
        }
      )
      |> render_submit()

    assert html =~ "Invalid skill name"
    assert Skills.get_skill!(skill.id).body == "Original."
    assert length(Skills.list_skills()) == 1
  end

  test "edit displays changeset errors returned by runtime sync", %{conn: conn} do
    with_skills_live_node_router(UpdateChangesetFailureRouter)
    skill = create_skill!(%{name: "router-edit-changeset", body: "Original."})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#skill-row-#{skill.id}"))

    html =
      view
      |> form("#skill-form",
        skill: %{
          "name" => "router-edit-changeset",
          "description" => "What this skill does, and when to use it.",
          "body" => "Changed.",
          "tags" => "",
          "active" => "true"
        }
      )
      |> render_submit()

    assert html =~ "is invalid"
    assert Skills.get_skill!(skill.id).body == "Original."
  end

  test "raw events normalize defensive MCP endpoint and tag payloads" do
    {:ok, socket} = SkillsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      SkillsLive.handle_event(
        "add_mcp_from_picker",
        %{"endpoint_id" => 123},
        socket
      )

    assert socket.assigns.form_mcp_endpoint_ids == [123]

    {:noreply, socket} =
      SkillsLive.handle_event(
        "remove_mcp",
        %{"id" => %{}},
        socket
      )

    assert socket.assigns.form_mcp_endpoint_ids == [123]

    {:noreply, socket} =
      SkillsLive.handle_event(
        "validate",
        %{
          "skill" => %{
            "name" => "raw-tags-skill",
            "description" => "What this skill does, and when to use it.",
            "body" => "Instructions.",
            "tags" => %{},
            "active" => true
          }
        },
        socket
      )

    assert socket.assigns.form[:tags].value == []

    {:noreply, socket} =
      SkillsLive.handle_event(
        "validate",
        %{
          "skill" => %{
            "name" => "raw-allowed-tools-skill",
            "description" => "What this skill does, and when to use it.",
            "body" => "Instructions.",
            "allowed_tools" => ["Read", "Bash"],
            "active" => true
          }
        },
        socket
      )

    assert socket.assigns.form[:allowed_tools].value == ["Read", "Bash"]

    {:noreply, socket} =
      SkillsLive.handle_event(
        "validate",
        %{
          "skill" => %{
            "name" => "raw-invalid-allowed-tools-skill",
            "description" => "What this skill does, and when to use it.",
            "body" => "Instructions.",
            "allowed_tools" => %{},
            "active" => true
          }
        },
        socket
      )

    assert socket.assigns.form[:allowed_tools].value == []
  end

  test "malformed asset-only upload entries cannot select script" do
    {:ok, socket} = SkillsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    socket =
      update_in(socket.assigns.uploads.skill_resources.entries, fn _entries ->
        [%{ref: "malformed", client_name: nil, progress: 100}]
      end)

    {:noreply, socket} =
      SkillsLive.handle_event("validate_skill_resource", %{"resource_type" => "script"}, socket)

    assert socket.assigns.resource_type == "reference"
  end

  test "remove_resource rejects defensive resource maps without dispatching" do
    with_skills_live_node_router(ResourceDeleteFailureRouter)
    {:ok, socket} = SkillsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    socket =
      socket
      |> Phoenix.Component.assign(:selected_skill, %Skill{id: 1, name: "defensive"})
      |> Phoenix.Component.assign(:skill_resources, [
        %{"name" => "string-name.md"},
        %{path: :atom_path},
        %{"path" => "string-path.md"},
        %{other: "unrelated"}
      ])

    {:noreply, socket} =
      SkillsLive.handle_event("remove_resource", %{"path" => "not-present.md"}, socket)

    assert socket.assigns.upload_toast.message == "Resource could not be removed"

    assert socket.assigns.skill_resources == [
             %{"name" => "string-name.md"},
             %{path: :atom_path},
             %{"path" => "string-path.md"},
             %{other: "unrelated"}
           ]
  end

  test "renders a nil resource type as Reference", %{conn: conn} do
    skill = create_skill!(%{name: "atom-resource"})

    Repo.insert!(%Resource{
      skill_id: skill.id,
      provider_resource_id: "atom-resource-id",
      name: "unknown-type.md",
      resource_type: nil,
      size: 0
    })

    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    open_skill(view, skill)

    html = render(view)

    assert html =~ "unknown-type.md"
    assert html =~ "Reference"
  end

  test "normalizes metadata and preserves direct map input" do
    {:ok, socket} = SkillsLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})

    {:noreply, socket} =
      SkillsLive.handle_event(
        "validate",
        %{
          "skill" => %{
            "name" => "metadata-raw",
            "description" => "Description.",
            "body" => "Instructions.",
            "metadata" => %{"owner" => "kept", "tier" => "silver"}
          }
        },
        socket
      )

    assert socket.assigns.form[:metadata].value == %{"owner" => "kept", "tier" => "silver"}

    {:noreply, socket} =
      SkillsLive.handle_event(
        "validate",
        %{"skill" => %{"metadata" => 123}},
        socket
      )

    assert socket.assigns.form[:metadata].value == %{}
  end

  test "normalizes binary and map tag/tool values through a form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")
    render_click(element(view, "#new-skill-button"))

    html =
      render_change(view, "validate", %{
        "skill" => %{
          "name" => "render-format",
          "description" => "Description.",
          "body" => "Instructions.",
          "tags" => "alpha",
          "allowed_tools" => "Read Bash",
          "metadata" => "owner=ops"
        }
      })

    assert html =~ ~s(value="alpha")
    assert html =~ ~s(value="Read Bash")
    assert html =~ ~s(owner=ops)

    html =
      render_change(view, "validate", %{
        "skill" => %{
          "name" => "render-empty",
          "description" => "Description.",
          "body" => "Instructions.",
          "tags" => %{},
          "allowed_tools" => %{},
          "metadata" => %{"zeta" => "last", "alpha" => "first"}
        }
      })

    assert html =~ ~s(name="skill[tags]" value="")
    assert html =~ ~s(name="skill[allowed_tools]" value="")
    assert html =~ "alpha=first\nzeta=last"
  end

  test "cancel hides the form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#new-skill-button"))
    assert has_element?(view, "#skill-form-drawer")

    render_click(element(view, "#close-skill-detail"))
    refute has_element?(view, "#skill-form-drawer")
  end

  test "delete shows router failures", %{conn: conn} do
    with_skills_live_node_router(DeleteFailureRouter)
    skill = create_skill!(%{name: "router-delete-failure"})

    {:ok, view, _html} = live(conn, ~p"/bo/skills")

    render_click(element(view, "#skill-row-#{skill.id}"))

    html = render_click(element(view, "#delete-skill-button"))

    assert html =~ "Failed to delete skill: :delete_failed"
    assert Skills.get_skill(skill.id)
  end
end
