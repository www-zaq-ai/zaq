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

  defp openssl!(directory, args) do
    case System.cmd("openssl", args, cd: directory, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {output, _} -> raise "test certificate generation failed: #{output}"
    end
  end
end
