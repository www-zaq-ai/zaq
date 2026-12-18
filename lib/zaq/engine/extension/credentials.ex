defmodule Zaq.Engine.Extension.Credentials do
  @moduledoc "Reads one bounded, owner-private Gateway credential publication."

  import Bitwise

  @manifest_limit 4_096
  @pem_limit 16_384
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  @doc "Loads one immutable credential snapshot; a missing publication is retryable."
  @spec load(String.t()) :: {:ok, map()} | {:error, :unreachable | :invalid_configuration}
  def load(root) do
    case load_snapshot(root) do
      {:error, :enoent} -> normalize(load_snapshot(root))
      result -> normalize(result)
    end
  rescue
    _ -> {:error, :invalid_configuration}
  end

  defp normalize({:ok, _} = result), do: result
  defp normalize({:error, :enoent}), do: {:error, :unreachable}
  defp normalize(_), do: {:error, :invalid_configuration}

  defp load_snapshot(root) do
    with {:ok, %File.Stat{uid: uid}} <- private_dir(root),
         {:ok, bytes} <- read(root, "current/manifest", uid, @manifest_limit),
         {:ok, %Jason.OrderedObject{values: fields}} <-
           Jason.decode(bytes, objects: :ordered_objects),
         {:ok, manifest} <- validate_manifest(fields),
         {:ok, path} <- checked_path(root, manifest["socket_path"], uid),
         :ok <- private_socket(path, uid),
         {:ok, roots} <- read_roots(root, manifest["ca_cert_paths"], uid),
         {:ok, cert_pem} <- read(root, manifest["client_cert_path"], uid, @pem_limit),
         {:ok, certs} <- decode_certs(cert_pem),
         {:ok, key_pem} <- read(root, manifest["client_private_key_path"], uid, @pem_limit),
         [{type, der, :not_encrypted}] <- :public_key.pem_decode(key_pem),
         true <- type in [:PrivateKeyInfo, :ECPrivateKey, :RSAPrivateKey] do
      {:ok,
       %{
         generation: manifest["credential_generation"],
         socket_path: path,
         server_name: manifest["server_name"],
         cacerts: roots,
         cert: certs,
         key: {type, der}
       }}
    end
  end

  defp validate_manifest(fields) when length(fields) == 7 do
    case Map.new(fields) do
      %{
        "format_version" => 1,
        "credential_generation" => generation,
        "socket_path" => socket,
        "server_name" => name,
        "ca_cert_paths" => roots,
        "client_cert_path" => cert,
        "client_private_key_path" => key
      } = manifest ->
        if valid_id?(generation) and valid_name?(name) and
             is_list(roots) and length(roots) in 1..2 and Enum.uniq(roots) == roots and
             Enum.all?([socket, cert, key | roots], &relative_path?/1) do
          {:ok, manifest}
        end

      _ ->
        {:error, :invalid_configuration}
    end
  end

  defp validate_manifest(_), do: {:error, :invalid_configuration}

  @doc false
  def valid_id?(id), do: is_binary(id) and Regex.match?(@uuid, id)

  defp valid_name?(name) when is_binary(name) and byte_size(name) <= 253 do
    labels = String.split(name, ".")

    Enum.all?(labels, &Regex.match?(~r/\A[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\z/, &1)) and
      :inet.parse_address(String.to_charlist(name)) == {:error, :einval}
  end

  defp valid_name?(_), do: false

  defp relative_path?(path) when is_binary(path) and byte_size(path) <= 512 do
    not Regex.match?(~r/[\x00-\x1f\x7f]/, path) and
      Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp relative_path?(_), do: false

  defp private_dir(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode} = stat} when (mode &&& 0o7777) == 0o700 ->
        {:ok, stat}

      {:error, _} = error ->
        error

      _ ->
        {:error, :unsafe_path}
    end
  end

  defp checked_path(root, relative, uid) do
    {parents, [name]} = Enum.split(String.split(relative, "/"), -1)

    Enum.reduce_while(parents, {:ok, root}, fn segment, {:ok, parent} ->
      path = Path.join(parent, segment)

      case private_dir(path) do
        {:ok, %File.Stat{uid: ^uid}} -> {:cont, {:ok, path}}
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :unsafe_path}}
      end
    end)
    |> case do
      {:ok, parent} -> {:ok, Path.join(parent, name)}
      error -> error
    end
  end

  defp private_socket(path, uid) do
    case File.lstat(path) do
      {:ok, %File.Stat{uid: ^uid, mode: mode}} when (mode &&& 0o177777) == 0o140600 ->
        :ok

      {:error, _} = error ->
        error

      _ ->
        {:error, :unsafe_path}
    end
  end

  defp read(root, relative, uid, limit) do
    # Checked ancestors are owner-private. Same-UID writers are inside the trust boundary.
    with {:ok, path} <- checked_path(root, relative, uid),
         {:ok, %File.Stat{uid: ^uid, type: :regular, links: 1, mode: mode, size: size}}
         when (mode &&& 0o7777) == 0o600 and size <= limit <- File.lstat(path),
         {:ok, io} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, bytes} when byte_size(bytes) <= limit <- :file.read(io, limit + 1),
             :eof <- :file.read(io, 1) do
          {:ok, bytes}
        else
          _ -> {:error, :invalid_configuration}
        end
      after
        :file.close(io)
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :unsafe_path}
    end
  end

  defp read_roots(root, paths, uid) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, roots} ->
      with {:ok, pem} <- read(root, path, uid, @pem_limit),
           {:ok, [der]} <- decode_certs(pem) do
        {:cont, {:ok, [der | roots]}}
      else
        {:error, _} = error -> {:halt, error}
        _ -> {:halt, {:error, :invalid_configuration}}
      end
    end)
  end

  defp decode_certs(pem) do
    case :public_key.pem_decode(pem) do
      entries when entries != [] ->
        if Enum.all?(entries, &match?({:Certificate, _, :not_encrypted}, &1)) do
          {:ok, Enum.map(entries, &elem(&1, 1))}
        else
          {:error, :invalid_configuration}
        end

      [] ->
        {:error, :invalid_configuration}
    end
  end
end
