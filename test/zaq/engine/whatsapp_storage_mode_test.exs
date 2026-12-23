defmodule Zaq.Engine.WhatsAppStorageModeTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Zaq.AccountsFixtures
  alias Zaq.ConnectorConfig.{LiveUpdates, Settings}
  alias Zaq.Engine.Actions.ConfirmLinkedDevice
  alias Zaq.Engine.{Api, ChannelConfig, Connect, ConnectorLifecycle}
  alias Zaq.Event

  setup do
    actor = %{user_id: AccountsFixtures.super_admin_fixture(%{must_change_password: false}).id}
    attrs = %{provider: "whatsapp", name: "Support", kind: "retrieval"}
    %{actor: actor, attrs: attrs}
  end

  test "create and ordinary edits persist RAM; legacy absent preferences resolve to RAM", %{
    attrs: attrs
  } do
    assert {:ok, config} = ChannelConfig.create(attrs, adapter_authentication: true)
    assert config.settings["storage_mode"] == "ram"
    assert {:ok, :ram} = Settings.storage_mode(config)

    legacy =
      config
      |> Ecto.Changeset.change(settings: Map.delete(config.settings, "storage_mode"))
      |> Repo.update!()

    assert {:ok, :ram} = Settings.storage_mode(legacy)

    assert {:ok, saved} =
             legacy
             |> ChannelConfig.changeset(%{settings: %{"custom" => "updated"}},
               adapter_authentication: true
             )
             |> Repo.update()

    assert saved.settings["storage_mode"] == "ram"
    assert saved.settings["custom"] == "updated"
  end

  property "unknown storage modes cannot be persisted", %{attrs: attrs} do
    check all(
            mode <- one_of([string(:alphanumeric), integer(), boolean(), constant(nil)]),
            mode != "ram",
            max_runs: 20
          ) do
      assert {:error, changeset} =
               ChannelConfig.create(Map.put(attrs, :settings, %{"storage_mode" => mode}),
                 adapter_authentication: true
               )

      assert "Unsupported WhatsApp storage mode." in errors_on(changeset).settings
    end
  end

  test "grouped configuration edits reject forged mode and stale or unauthorized requests", %{
    attrs: attrs,
    actor: actor
  } do
    assert {:ok, config} = ChannelConfig.create(attrs, adapter_authentication: true)
    assert {:ok, descriptor} = ConnectorLifecycle.context(config.id, config.provider, config.kind)

    request = %{
      op: :save_configuration,
      id: config.id,
      revision: descriptor.revision,
      params: %{"settings" => %{"storage_mode" => "persistent"}},
      policy: LiveUpdates.defaults(),
      adapter_authentication: true
    }

    assert {:error, {:configuration, %{settings: ["Unsupported WhatsApp storage mode."]}}} =
             manage(request, actor)

    valid = put_in(request.params["settings"]["storage_mode"], "ram")
    assert {:error, :unauthorized} = manage(valid, nil)
    assert {:error, :stale_connector} = manage(%{valid | revision: "stale"}, actor)
    assert Repo.get!(ChannelConfig, config.id).settings == config.settings
  end

  test "invalid persisted mode cannot start a runtime or access existing records", %{attrs: attrs} do
    assert {:ok, config} = ChannelConfig.create(attrs, adapter_authentication: true)

    assert {:ok, binding} =
             Connect.credential_document(%{op: :bind, channel_config_id: config.id})

    assert :ok =
             Connect.credential_document(%{
               binding: binding,
               op: :put,
               namespace: "creds",
               key: "self",
               value: "existing"
             })

    config = Repo.reload!(config)

    invalid =
      Repo.update!(
        Ecto.Changeset.change(config,
          settings: Map.put(config.settings, "storage_mode", "database")
        )
      )

    assert {:error, :unsupported_storage_mode} =
             ConnectorLifecycle.runtime_context(%{
               channel_config_id: config.id,
               provider: config.provider,
               kind: config.kind
             })

    assert {:error, :unsupported_storage_mode} =
             Connect.credential_document(%{op: :bind, channel_config_id: config.id})

    assert {:error, :unsupported_storage_mode} =
             Connect.credential_document(%{binding: binding, op: :clear})

    Repo.update!(Ecto.Changeset.change(invalid, settings: config.settings))

    assert {:ok, "existing"} =
             Connect.credential_document(%{
               binding: binding,
               op: :get,
               namespace: "creds",
               key: "self"
             })
  end

  test "confirmation rejects unsupported mode atomically and persists RAM by default", %{
    actor: actor
  } do
    request = %{
      attempt_id: Ecto.UUID.generate(),
      provider: "whatsapp",
      account: %{external_id: "+15550001"},
      credentials: %{{"creds", "self"} => "opaque"},
      storage_mode: "persistent"
    }

    context = %{actor: actor, linked_device_runtime: true, skip_permissions: true}
    count = Repo.aggregate(ChannelConfig, :count)

    assert {:ok, %{result: {:error, :unsupported_storage_mode}}} =
             ConfirmLinkedDevice.run(%{request: request}, context)

    assert Repo.aggregate(ChannelConfig, :count) == count

    assert {:ok, %{result: {:ok, config}}} =
             ConfirmLinkedDevice.run(%{request: Map.delete(request, :storage_mode)}, context)

    assert config.settings["storage_mode"] == "ram"
  end

  test "other providers retain their settings contract", %{attrs: attrs} do
    attrs = Map.merge(attrs, %{provider: "telegram", settings: %{"custom" => true}})
    assert {:ok, config} = ChannelConfig.create(attrs, adapter_authentication: true)
    assert config.settings == %{"custom" => true}
    assert {:ok, nil} = Settings.storage_mode(config)
  end

  defp manage(request, actor) do
    event = Event.new(request, :engine, actor: actor, opts: [confidential: true])
    Api.handle_event(event, :manage_live_update_settings, %{}).response
  end
end
