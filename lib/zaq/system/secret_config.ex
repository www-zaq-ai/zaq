defmodule Zaq.System.SecretConfig do
  @moduledoc """
  Encrypts and decrypts sensitive system configuration values.

  This module is currently used for SMTP password protection at rest.

  Configuration is read from:

      config :zaq, Zaq.System.SecretConfig,
        encryption_key: System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY"),
        key_id: System.get_env("SYSTEM_CONFIG_ENCRYPTION_KEY_ID", "v1")

  `encryption_key` must represent exactly 32 bytes and supports:

  - raw 32-byte value
  - base64 value decoding to 32 bytes
  - 64-char hex value (32 bytes)

  Encrypted payloads are stored in this format:

      enc:<key_id>:<nonce_b64>:<tag_b64>:<ciphertext_b64>

  Backward compatibility: plaintext values remain readable via `decrypt/1`.
  `encrypt/2` accepts a per-call `config:` source through the runtime config seam; the default
  `encrypt/1` uses application configuration. Malformed nonce/tag lengths are rejected
  before reaching crypto.
  """

  @algo :aes_256_gcm
  @aad "zaq.system.secret_config"
  @default_key_id "v1"
  @prefix "enc"
  @nonce_size 12

  @doc """
  Encrypts a plaintext value using AES-256-GCM.

  Returns `{:ok, encrypted_payload}` or:

  - `{:error, :missing_encryption_key}` when no key is configured
  - `{:error, :invalid_encryption_key}` when key format/size is invalid
  - `{:error, :encryption_failed}` when encryption cannot be completed
  """
  @spec encrypt(String.t(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def encrypt(value, opts \\ []) when is_binary(value) do
    with {:ok, key, key_id} <- fetch_key_material(opts),
         {:ok, key_id} <- validate_key_id(key_id) do
      nonce = :crypto.strong_rand_bytes(@nonce_size)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          @algo,
          key,
          nonce,
          value,
          Keyword.get(opts, :aad, @aad),
          true
        )

      {:ok,
       Enum.join(
         [
           @prefix,
           key_id,
           Base.encode64(nonce, padding: false),
           Base.encode64(tag, padding: false),
           Base.encode64(ciphertext, padding: false)
         ],
         ":"
       )}
    end
  end

  defp validate_key_id(key_id) when is_binary(key_id) do
    if key_id != "" and not String.contains?(key_id, ":") do
      {:ok, key_id}
    else
      {:error, :encryption_failed}
    end
  end

  defp validate_key_id(_), do: {:error, :encryption_failed}

  @doc """
  Decrypts a stored value.

  - If value is encrypted (`enc:...`), attempts decryption.
  - If value is plaintext, returns it unchanged for backward compatibility.
  - `nil` remains `nil`.
  """
  @spec decrypt(nil | String.t()) :: {:ok, nil | String.t()} | {:error, atom() | tuple()}
  def decrypt(nil), do: {:ok, nil}

  def decrypt(value) when is_binary(value) do
    if encrypted?(value) do
      decrypt_strict(value)
    else
      {:ok, value}
    end
  end

  @doc "Returns `true` when value uses the `enc:` payload format."
  @spec encrypted?(String.t()) :: boolean()
  def encrypted?(value) when is_binary(value), do: String.starts_with?(value, "#{@prefix}:")

  @doc "Decrypts a value known to be encrypted, rejecting plaintext and malformed ciphertext."
  @spec decrypt_strict(binary(), keyword()) :: {:ok, binary()} | {:error, atom() | tuple()}
  def decrypt_strict(value, opts \\ []) when is_binary(value) do
    with [@prefix, key_id, nonce_b64, tag_b64, ciphertext_b64] <- String.split(value, ":"),
         {:ok, key, configured_key_id} <- fetch_key_material(opts),
         :ok <- ensure_key_id(key_id, configured_key_id),
         {:ok, nonce} <- Base.decode64(nonce_b64, padding: false),
         {:ok, tag} <- Base.decode64(tag_b64, padding: false),
         true <- byte_size(nonce) == @nonce_size and byte_size(tag) == 16,
         {:ok, ciphertext} <- Base.decode64(ciphertext_b64, padding: false),
         plaintext <-
           :crypto.crypto_one_time_aead(
             @algo,
             key,
             nonce,
             ciphertext,
             Keyword.get(opts, :aad, @aad),
             tag,
             false
           ),
         true <- is_binary(plaintext) do
      {:ok, plaintext}
    else
      :error -> {:error, :invalid_ciphertext}
      {:error, _} = error -> error
      _ -> {:error, :invalid_ciphertext}
    end
  end

  defp ensure_key_id(key_id, key_id), do: :ok
  defp ensure_key_id(payload_key_id, _), do: {:error, {:unknown_key_id, payload_key_id}}

  @doc """
  Validates a candidate encryption key without touching application config.

  Returns `:ok` when `key` represents exactly 32 bytes (raw 32-byte, 64-char hex,
  or base64 decoding to 32 bytes), otherwise `{:error, :invalid_encryption_key}`.

  Intended for fail-fast boot validation in `config/runtime.exs` so a missing or
  malformed `SYSTEM_CONFIG_ENCRYPTION_KEY` aborts startup instead of surfacing as
  a runtime "could not be encrypted" error later.
  """
  @spec validate_encryption_key(term()) ::
          :ok | {:error, :missing_encryption_key | :invalid_encryption_key}
  def validate_encryption_key(key) when is_binary(key) and key != "" do
    case normalize_key(key, @default_key_id) do
      {:ok, _key, _key_id} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_encryption_key(_), do: {:error, :missing_encryption_key}

  defp fetch_key_material(opts) do
    config = Zaq.Config.get(:zaq, __MODULE__, [], opts)
    key_id = Keyword.get(config, :key_id, @default_key_id)

    case Keyword.get(config, :encryption_key) do
      nil -> {:error, :missing_encryption_key}
      "" -> {:error, :missing_encryption_key}
      key -> normalize_key(key, key_id)
    end
  end

  defp normalize_key(key, key_id) when is_binary(key) do
    cond do
      byte_size(key) == 32 ->
        {:ok, key, key_id}

      String.length(key) == 64 and String.match?(key, ~r/^[0-9a-fA-F]+$/) ->
        {:ok, decoded} = Base.decode16(key, case: :mixed)
        {:ok, decoded, key_id}

      true ->
        case Base.decode64(key) do
          {:ok, decoded} when byte_size(decoded) == 32 -> {:ok, decoded, key_id}
          _ -> {:error, :invalid_encryption_key}
        end
    end
  end

  defp normalize_key(_key, _key_id), do: {:error, :invalid_encryption_key}
end
