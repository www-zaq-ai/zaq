defmodule Zaq.ExtensionGateway.Certificates do
  @moduledoc false

  def generate!(directory) do
    File.mkdir_p!(directory)
    File.chmod!(directory, 0o700)

    openssl!(directory, ~w(req -x509 -newkey ed25519 -nodes -days 1
      -keyout ca.key -out ca.pem -subj /CN=ExtensionTestCA
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign))

    for {identity, usage} <- [{"server", "serverAuth"}, {"client", "clientAuth"}] do
      openssl!(directory, [
        "req",
        "-new",
        "-newkey",
        "ed25519",
        "-nodes",
        "-keyout",
        "#{identity}.key",
        "-out",
        "#{identity}.csr",
        "-subj",
        "/CN=gateway.local"
      ])

      File.write!(Path.join(directory, "#{identity}.ext"), """
      basicConstraints=critical,CA:FALSE
      keyUsage=critical,digitalSignature
      extendedKeyUsage=#{usage}
      subjectAltName=DNS:gateway.local
      """)

      openssl!(directory, [
        "x509",
        "-req",
        "-days",
        "1",
        "-in",
        "#{identity}.csr",
        "-CA",
        "ca.pem",
        "-CAkey",
        "ca.key",
        "-CAcreateserial",
        "-out",
        "#{identity}.pem",
        "-extfile",
        "#{identity}.ext"
      ])
    end

    for name <- ~w(ca.pem client.pem client.key server.pem server.key) do
      File.chmod!(Path.join(directory, name), 0o600)
    end

    current = Path.join(directory, "current")
    File.mkdir_p!(current)
    File.chmod!(current, 0o700)
    path = Path.join(current, "manifest")

    File.write!(
      path,
      Jason.encode!(%{
        format_version: 1,
        credential_generation: Ecto.UUID.generate(),
        socket_path: "gateway.sock",
        server_name: "gateway.local",
        ca_cert_paths: ["ca.pem"],
        client_cert_path: "client.pem",
        client_private_key_path: "client.key"
      })
    )

    File.chmod!(path, 0o600)
    [shared_root: directory]
  end

  def update_manifest!([shared_root: directory], changes) do
    path = Path.join(directory, "current/manifest")
    updated = path |> File.read!() |> Jason.decode!() |> Map.merge(changes)
    temporary = path <> ".test"
    File.write!(temporary, Jason.encode!(updated))
    File.chmod!(temporary, 0o600)
    File.rename!(temporary, path)
  end

  def publish!([shared_root: target], [shared_root: source], opts \\ []) do
    unless Path.type(target) == :absolute and Path.type(source) == :absolute,
      do: raise(ArgumentError, "shared roots must be absolute paths")

    target_current = Path.join(target, "current")
    source_current = Path.join(source, "current")
    File.mkdir_p!(target_current)
    File.chmod!(target_current, 0o700)

    source_manifest =
      source_current
      |> Path.join("manifest")
      |> File.read!()
      |> Jason.decode!()

    relative = Path.relative_to(source, target)

    unless Path.type(relative) == :relative and relative not in ["", ".", ".."] and
             not String.starts_with?(relative, "../"),
           do: raise(ArgumentError, "source must be a descendant of target")

    manifest =
      source_manifest
      |> Map.update!("socket_path", &Path.join(relative, &1))
      |> Map.update!("ca_cert_paths", &Enum.map(&1, fn path -> Path.join(relative, path) end))
      |> Map.update!("client_cert_path", &Path.join(relative, &1))
      |> Map.update!("client_private_key_path", &Path.join(relative, &1))
      |> maybe_generation(Keyword.get(opts, :credential_generation))

    path = Path.join(target_current, "manifest")
    temporary = path <> ".#{System.unique_integer([:positive])}.tmp"
    File.write!(temporary, Jason.encode!(manifest), [:binary, :exclusive])
    File.chmod!(temporary, 0o600)
    File.rename!(temporary, path)
    :ok
  end

  defp maybe_generation(manifest, nil), do: manifest

  defp maybe_generation(manifest, generation),
    do: Map.put(manifest, "credential_generation", generation)

  defp openssl!(directory, args) do
    case System.cmd("openssl", args, cd: directory, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, _} -> raise "test certificate generation failed: #{output}"
    end
  end
end
