defmodule Zaq.Engine.Extension.CredentialsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Credentials
  alias Zaq.ExtensionGateway

  setup do
    root = Path.join(System.tmp_dir!(), "zxc-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    socket = Path.join(root, "gateway.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, socket}])
    File.chmod!(socket, 0o600)

    on_exit(fn ->
      :gen_tcp.close(listener)
      File.rm_rf!(root)
    end)

    settings = ExtensionGateway.certificates!(root)
    baseline = manifest(root)

    originals =
      Map.new(~w(ca.pem client.pem client.key), fn name ->
        {name, File.read!(Path.join(root, name))}
      end)

    {:ok,
     root: root,
     settings: settings,
     listener: listener,
     socket: socket,
     baseline: baseline,
     originals: originals}
  end

  test "loads the generated immutable snapshot", %{
    root: root,
    baseline: manifest,
    originals: originals
  } do
    assert {:ok, credentials} = Credentials.load(root)
    assert credentials.generation == manifest["credential_generation"]
    assert credentials.socket_path == Path.join(root, "gateway.sock")
    assert credentials.server_name == "gateway.local"
    assert credentials.cacerts == [pem_der(originals["ca.pem"], :Certificate)]
    assert credentials.cert == [pem_der(originals["client.pem"], :Certificate)]
    key = :public_key.pem_decode(originals["client.key"])
    assert [{type, der, :not_encrypted}] = key
    assert credentials.key == {type, der}
  end

  test "rescues malformed root values" do
    assert {:error, :invalid_configuration} = Credentials.load(%{})
  end

  test "requires exactly seven unique fields and format version one", %{
    root: root,
    baseline: baseline
  } do
    assert_invalid(root, baseline, %{"format_version" => 2})

    write_raw_manifest(
      root,
      ~s({"format_version":1,"credential_generation":"#{baseline["credential_generation"]}","socket_path":"gateway.sock","server_name":"gateway.local","ca_cert_paths":["ca.pem"],"client_cert_path":"client.pem","socket_path":"gateway.sock"})
    )

    assert {:error, :invalid_configuration} = Credentials.load(root)
    write_raw_manifest(root, Jason.encode!(Map.put(baseline, "extra", "field")))
    assert {:error, :invalid_configuration} = Credentials.load(root)
  end

  test "rejects invalid server names and paths", %{root: root, baseline: baseline} do
    for name <- [42, String.duplicate("a", 254)] do
      assert_invalid(root, baseline, %{"server_name" => name})
    end

    for path <- [42, String.duplicate("a", 513)] do
      assert_invalid(root, baseline, %{"socket_path" => path})
    end
  end

  test "requires a private, real root directory", %{root: root, baseline: baseline} do
    File.chmod!(root, 0o755)
    assert_invalid(root, baseline)
    File.chmod!(root, 0o700)
    alias_root = root <> "-alias"
    on_exit(fn -> File.rm(alias_root) end)
    File.ln_s!(root, alias_root)
    assert {:error, :invalid_configuration} = Credentials.load(alias_root)
  end

  test "missing socket is unreachable and unsafe ancestors are invalid", %{
    root: root,
    baseline: baseline
  } do
    assert_unreachable(root, baseline, %{"socket_path" => "missing/gateway.sock"})
    private = Path.join(root, "private")
    File.mkdir!(private)
    File.chmod!(private, 0o700)
    File.ln_s!(private, Path.join(root, "alias"))
    assert_invalid(root, baseline, %{"socket_path" => "alias/gateway.sock"})
  end

  test "rejects socket paths owned by unsafe entries", %{
    root: root,
    socket: socket,
    baseline: baseline
  } do
    File.ln_s!("gateway.sock", Path.join(root, "alias.sock"))
    assert_invalid(root, baseline, %{"socket_path" => "alias.sock"})
    File.rm!(Path.join(root, "alias.sock"))
    File.chmod!(socket, 0o660)
    assert_invalid(root, baseline)
    File.rm!(socket)
    File.write!(socket, "regular")
    File.chmod!(socket, 0o600)
    assert_invalid(root, baseline)
  end

  test "requires safe private client key files", %{
    root: root,
    baseline: baseline,
    originals: originals
  } do
    File.rm!(Path.join(root, "client.key"))
    assert_unreachable(root, baseline)
    File.write!(Path.join(root, "client.key"), "key")
    File.chmod!(Path.join(root, "client.key"), 0o600)
    File.ln_s!("client.key", Path.join(root, "alias.key"))
    assert_invalid(root, baseline, %{"client_private_key_path" => "alias.key"})
    File.rm!(Path.join(root, "client.key"))
    on_exit(fn -> File.rm(Path.join(root, "hard.key")) end)
    assert :ok = File.ln(Path.join(root, "client.pem"), Path.join(root, "hard.key"))
    assert_invalid(root, baseline, %{"client_private_key_path" => "hard.key"})
    File.rm!(Path.join(root, "hard.key"))
    File.write!(Path.join(root, "client.key"), "key")
    File.chmod!(Path.join(root, "client.key"), 0o644)
    assert_invalid(root, baseline)
    File.chmod!(Path.join(root, "client.key"), 0o600)
    File.write!(Path.join(root, "client.key"), String.duplicate("x", 16_385))
    assert_invalid(root, baseline)
    File.write!(Path.join(root, "client.key"), originals["client.key"])
    write_raw_manifest(root, String.duplicate(" ", 4_097))
    assert {:error, :invalid_configuration} = Credentials.load(root)
  end

  test "requires readable CA certificate files", %{
    root: root,
    baseline: baseline,
    originals: originals
  } do
    File.rm!(Path.join(root, "ca.pem"))
    assert_unreachable(root, baseline)
    write_pem(root, "ca.pem", "plaintext")
    assert_invalid(root, baseline)
    write_pem(root, "ca.pem", originals["ca.pem"] <> originals["ca.pem"])
    assert_invalid(root, baseline)
  end

  test "accepts a two-certificate client chain", %{root: root, originals: originals} do
    write_pem(root, "client.pem", originals["client.pem"] <> originals["ca.pem"])
    assert {:ok, %{cert: [_, _]}} = Credentials.load(root)
  end

  test "rejects mixed certificate/key PEM and multiple private-key blocks", %{
    root: root,
    baseline: baseline,
    originals: originals
  } do
    write_pem(root, "client.pem", originals["client.pem"] <> originals["client.key"])
    assert_invalid(root, baseline)
    write_pem(root, "client.pem", originals["client.pem"])
    write_pem(root, "client.key", originals["client.key"] <> originals["client.key"])
    assert_invalid(root, baseline)
  end

  property "rejects unsafe relative paths", %{root: root, baseline: baseline} do
    check all(
            path <- member_of(["../x", "/absolute", "", ".", "a//b", "a/./b", "a/../b", "a\nb"]),
            max_runs: 30
          ) do
      for key <- ["socket_path", "client_cert_path", "client_private_key_path", "ca_cert_paths"] do
        value = if key == "ca_cert_paths", do: [path], else: path
        assert_invalid(root, baseline, %{key => value})
      end
    end
  end

  property "rejects invalid DNS names", %{root: root, baseline: baseline} do
    check all(
            name <-
              member_of(["-bad.example", "bad-.example", "a..b", "", "127.0.0.1", "2001:db8::1"]),
            max_runs: 30
          ) do
      assert_invalid(root, baseline, %{"server_name" => name})
    end
  end

  property "rejects malformed generation identifiers", %{root: root, baseline: baseline} do
    check all(
            id <-
              member_of([
                "00000000-0000-0000-0000-000000000000",
                "00000000-0000-4abc-7abc-000000000000",
                "not-a-uuid"
              ]),
            max_runs: 30
          ) do
      assert_invalid(root, baseline, %{"credential_generation" => id})
    end
  end

  property "rejects empty, duplicate, or oversized CA lists", %{root: root, baseline: baseline} do
    check all(
            paths <- member_of([[], ["ca.pem", "ca.pem"], ["ca.pem", "ca.pem", "ca.pem"]]),
            max_runs: 30
          ) do
      assert_invalid(root, baseline, %{"ca_cert_paths" => paths})
    end
  end

  defp manifest(root),
    do: root |> Path.join("current/manifest") |> File.read!() |> Jason.decode!()

  defp write_manifest(root, baseline, changes) do
    updated = Map.merge(baseline, changes)
    write_raw_manifest(root, Jason.encode!(updated))
  end

  defp write_raw_manifest(root, bytes) do
    path = Path.join(root, "current/manifest")
    File.write!(path, bytes)
    File.chmod!(path, 0o600)
  end

  defp assert_invalid(root, baseline, changes \\ %{}) do
    write_manifest(root, baseline, changes)
    assert {:error, :invalid_configuration} = Credentials.load(root)
  end

  defp assert_unreachable(root, baseline, changes \\ %{}) do
    write_manifest(root, baseline, changes)
    assert {:error, :unreachable} = Credentials.load(root)
  end

  defp write_pem(root, name, contents) do
    path = Path.join(root, name)
    File.write!(path, contents)
    File.chmod!(path, 0o600)
  end

  defp pem_der(contents, type) do
    assert [{^type, der, :not_encrypted}] = :public_key.pem_decode(contents)
    der
  end
end
