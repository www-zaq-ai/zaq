defmodule Zaq.Engine.Connect.LinkedDeviceCredentialsTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  alias Jido.Chat.Storage.Request
  alias Jido.Chat.WhatsApp.Adapter
  alias Jido.Chat.WhatsApp.Storage.Request, as: Wire
  alias Jido.Chat.WhatsApp.Transport.NamespaceStorage
  alias Zaq.Channels.JidoChatBridge
  alias Zaq.ConnectorConfig.Settings
  alias Zaq.Engine.{ChannelConfig, Connect, OutboundHttp}
  alias Zaq.Engine.Connect.{Credential, Grant, LinkedDeviceCredentials}
  alias Zaq.Engine.Extension.HttpCredentials.Contract
  alias Zaq.{Event, HttpRequest, NodeRouter}
  alias Zaq.Types.EncryptedString

  @key Wire.encode(:self)
  @get %{op: :get, namespace: "creds", key: @key}

  defmodule Policy do
    def get_outbound_http_policy do
      %Zaq.System.OutboundHttpPolicy{enabled: true, allowed_methods: ["GET"]}
    end
  end

  setup do
    config = connector()
    value = Wire.encode(%{identity: "first", counter: 1})

    {:ok, binding} =
      LinkedDeviceCredentials.provision(config, %{{"creds", @key} => value}, Ecto.UUID.generate())

    opts =
      JidoChatBridge.runtime_options(config,
        device_binding: binding,
        storage_namespaces: [creds: :host]
      )

    %{config: config, binding: binding, value: value, sink: opts[:sink_mfa]}
  end

  test "the retained pairing sink accepts only the confirmed attempt and provider", ctx do
    attempt = %{provider: ctx.config.provider, attempt_id: ctx.binding.attempt_id}
    opts = JidoChatBridge.runtime_options(attempt, storage_namespaces: [creds: :host])
    assert {JidoChatBridge, :from_listener, [^attempt]} = opts[:sink_mfa]
    assert {:ok, ctx.value} == Request.call(opts[:sink_mfa], ctx.binding, @get)

    for other <- [%{attempt | attempt_id: Ecto.UUID.generate()}, %{attempt | provider: "other"}] do
      sink = JidoChatBridge.runtime_options(other, [])[:sink_mfa]
      assert {:error, :unauthorized} = Request.call(sink, ctx.binding, @get)
    end
  end

  test "only trusted runtime options choose storage and the sink", ctx do
    ingress = %{"sync_history" => true, "storage_namespaces" => %{"creds" => "host"}}

    config = %{
      ctx.config
      | provider: "telegram",
        settings: %{"jido_chat" => %{"ingress" => ingress}}
    }

    opts = JidoChatBridge.runtime_options(config, sink_mfa: :injected)
    assert Settings.jido_chat_ingress(config)["sync_history"]
    refute Map.has_key?(Settings.jido_chat_ingress(config), "storage_namespaces")
    refute Keyword.has_key?(opts, :storage_namespaces)
    assert {JidoChatBridge, :from_listener, [^config]} = opts[:sink_mfa]

    assert JidoChatBridge.runtime_options(config, storage_namespaces: [example: :file])[
             :storage_namespaces
           ] == [example: :file]
  end

  @tag :tmp_dir
  test "the adapter recovers the complete updated record and keeps sessions on file", ctx do
    %{config: config, binding: binding, tmp_dir: root} = ctx
    {store, profile} = open_store(config, binding, root)

    assert {:ok, %{identity: "first", counter: 1}} =
             NamespaceStorage.get(store, profile, :creds, :self)

    updated = %{identity: <<1, 2>>, keys: %{12 => <<0, 255>>}, counters: [12, 13]}
    assert :ok = NamespaceStorage.put(store, profile, :creds, :self, updated)
    assert :ok = NamespaceStorage.put(store, profile, :session, "peer", "file only")
    assert {:ok, ^binding} = LinkedDeviceCredentials.binding_for(config)
    {reopened, ^profile} = open_store(config, binding, root)
    assert {:ok, ^updated} = NamespaceStorage.get(reopened, profile, :creds, :self)
    assert {:ok, "file only"} = NamespaceStorage.get(reopened, profile, :session, "peer")
    assert {:ok, [:self]} = NamespaceStorage.list_keys(reopened, profile, :creds)

    ciphertext = stored_value(binding)
    assert EncryptedString.encrypted?(ciphertext)
    refute ciphertext =~ Wire.encode(updated)
    refute inspect(binding) =~ binding.profile
    refute inspect(reopened.options) =~ binding.profile
  end

  test "shared listings, extensions, HTTP and grants cannot consume a device secret", %{
    binding: binding
  } do
    id = binding.credential_id

    assert %Credential{auth_kind: "api_key", access_scope: "linked_device", provider: "whatsapp"} =
             device = Repo.get!(Credential, id)

    refute Enum.any?(Connect.list_credentials(), &(&1.id == id))
    assert {:error, :not_found} = Connect.fetch_credential(id)
    assert {:error, :not_found} = Connect.fetch_credential(id, Contract.execution_access())
    assert {:error, :not_found} = Connect.issue_grant(%{credential_id: id})
    assert {:error, :not_found} = Connect.replace_credential_grant(id, :org, %{api_key: "other"})

    refute Connect.change_credential_grant(%Grant{}, device, %{
             owner_type: "org",
             api_key: "other"
           }).valid?

    assert {:error, %{reason: :credential_unavailable}} = Connect.resolve_credential(id, nil)
    refute Repo.get_by(Grant, credential_id: id)

    {:ok, request} =
      HttpRequest.build(%{method: "GET", url: "https://api.example.com/", credential_id: id})

    assert {:error, :credential_not_found, _} =
             OutboundHttp.prepare(request, system_module: Policy)
  end

  test "rejects another profile, a mismatched account and a disabled connector", ctx do
    %{binding: binding, sink: sink, config: config} = ctx
    other = connector()

    {:ok, second} =
      LinkedDeviceCredentials.provision(
        other,
        %{{"creds", @key} => ctx.value},
        Ecto.UUID.generate()
      )

    assert {:error, :unauthorized} = Request.call(sink, second, @get)
    assert {:error, :unauthorized} = LinkedDeviceCredentials.execute(other.id, binding, @get)

    assert {:error, :unauthorized} =
             Request.call(sink, %{binding | profile: "stale"}, %{op: :clear})

    Repo.update!(change(config, enabled: false))
    assert {:error, :unauthorized} = Request.call(sink, binding, @get)
    Repo.update!(change(other, settings: %{"account_id" => "changed"}))
    assert {:error, :unauthorized} = LinkedDeviceCredentials.binding_for(other)
  end

  test "a delayed clear after disable requires an explicit archive", ctx do
    disabled = Repo.update!(change(ctx.config, enabled: false))
    assert {:error, :unauthorized} = Request.call(ctx.sink, ctx.binding, %{op: :clear})
    assert is_binary(stored_value(ctx.binding))
    assert {:ok, binding} = LinkedDeviceCredentials.prepare_cleanup(disabled)
    assert binding == ctx.binding
    assert :ok = Request.call(ctx.sink, binding, %{op: :clear})
    assert is_nil(stored_value(binding))
  end

  test "storage requires trusted context and confidential dispatch", ctx do
    request = %Request{binding: ctx.binding, request: @get}

    opts = [
      action: :linked_device_storage,
      device_context: %{
        device_binding: ctx.binding,
        id: ctx.config.id,
        provider: ctx.config.provider
      }
    ]

    for options <- [opts, [action: :linked_device_storage, confidential: true]] do
      event = Event.new(request, :engine, opts: options)
      assert %{request: nil, response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    end
  end

  test "concurrent replacements leave exactly one complete credential", ctx do
    values = for n <- 1..4, do: Wire.encode(%{counter: n, keys: List.duplicate(n, 128)})

    tasks =
      Enum.map(values, fn value ->
        Task.async(fn ->
          Request.call(ctx.sink, ctx.binding, Map.merge(@get, %{op: :put, value: value}))
        end)
      end)

    assert Enum.map(tasks, &Task.await/1) == [:ok, :ok, :ok, :ok]
    assert {:ok, saved} = Request.call(ctx.sink, ctx.binding, @get)
    assert saved in values
  end

  test "provisioning accepts only the credentials singleton and never replaces a profile", ctx do
    extra = %{{"creds", @key} => ctx.value, {"session", @key} => "unexpected"}
    attempt = Ecto.UUID.generate()

    assert {:error, :invalid_credentials} =
             LinkedDeviceCredentials.provision(ctx.config, extra, attempt)

    assert {:error, :invalid_credentials} =
             LinkedDeviceCredentials.provision(ctx.config, %{}, attempt)

    duplicate = %{{"creds", @key} => Wire.encode(%{identity: "other"})}

    assert {:error, :storage_unavailable} =
             LinkedDeviceCredentials.provision(ctx.config, duplicate, attempt)

    assert {:ok, ctx.value} == Request.call(ctx.sink, ctx.binding, @get)
  end

  property "only the encoded self key in the creds namespace is accepted", ctx do
    check all(
            namespace <- member_of(["creds", "session", "unknown"]),
            key <- binary(max_length: 16),
            key != @key,
            max_runs: 12
          ) do
      request = %{op: :put, namespace: namespace, key: key, value: ctx.value}
      assert {:error, :invalid_storage_request} = Request.call(ctx.sink, ctx.binding, request)
    end
  end

  test "unreadable credentials never become missing or get overwritten", ctx do
    id = ctx.binding.credential_id
    Repo.query!("UPDATE connect_credentials SET api_key = 'enc:broken' WHERE id = $1", [id])
    assert {:error, :storage_unavailable} = Request.call(ctx.sink, ctx.binding, @get)
    put = Map.merge(@get, %{op: :put, value: ctx.value})
    assert {:error, :storage_unavailable} = Request.call(ctx.sink, ctx.binding, put)
    assert stored_value(ctx.binding) == "enc:broken"
  end

  test "deletion distinguishes absence and repeated logout fences stale writes", ctx do
    assert :ok = Request.call(ctx.sink, ctx.binding, %{@get | op: :delete})
    assert :error = Request.call(ctx.sink, ctx.binding, @get)
    assert {:ok, []} = Request.call(ctx.sink, ctx.binding, %{op: :list_keys, namespace: "creds"})
    put = Map.merge(@get, %{op: :put, value: ctx.value})
    assert :ok = Request.call(ctx.sink, ctx.binding, put)
    assert :ok = Request.call(ctx.sink, ctx.binding, %{op: :clear})
    assert :ok = Request.call(ctx.sink, ctx.binding, %{op: :clear})
    assert {:error, :unauthorized} = Request.call(ctx.sink, ctx.binding, put)
    assert {:error, :unauthorized} = LinkedDeviceCredentials.binding_for(ctx.config)
    assert is_nil(stored_value(ctx.binding))
  end

  defp connector do
    Repo.insert!(%ChannelConfig{
      name: Ecto.UUID.generate(),
      provider: "whatsapp",
      kind: "retrieval",
      enabled: true,
      url: "",
      token: "",
      settings: %{"account_id" => Ecto.UUID.generate()}
    })
  end

  defp open_store(config, binding, root) do
    opts =
      JidoChatBridge.runtime_options(config,
        device_binding: binding,
        storage_namespaces: [creds: :host]
      )

    assert opts[:storage_namespaces] == [creds: :host]
    assert {:ok, prepared} = Adapter.prepare_connection([storage_root: root] ++ opts)
    store = NamespaceStorage.new(profile: prepared.profile, options: prepared.storage_route)
    {store, prepared.profile}
  end

  defp stored_value(binding) do
    Repo.one!(
      from c in Credential,
        where: c.id == ^binding.credential_id,
        select: fragment("?::text", c.api_key)
    )
  end
end
