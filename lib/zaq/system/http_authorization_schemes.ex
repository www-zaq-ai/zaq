defmodule Zaq.System.HttpAuthorizationSchemes do
  @moduledoc "Validates custom HTTP Authorization schemes and resolves their configured spelling."

  @max_schemes 32
  @max_name_bytes 64
  @token ~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/

  @doc "Validates a bounded, case-insensitively unique list of custom scheme names."
  def validate(schemes) when is_list(schemes) and length(schemes) <= @max_schemes do
    with true <- Enum.all?(schemes, &valid_name?/1),
         keys <- Enum.map(schemes, &String.downcase(&1, :ascii)),
         true <- length(Enum.uniq(keys)) == length(keys) do
      {:ok, schemes}
    else
      _ -> :error
    end
  end

  def validate(_), do: :error

  @doc "Checks HTTP token syntax and reserves the built-in Authorization schemes."
  def valid_name?(name) when is_binary(name) and byte_size(name) in 1..@max_name_bytes do
    Regex.match?(@token, name) and String.downcase(name, :ascii) not in ["basic", "bearer"]
  end

  def valid_name?(_), do: false

  @doc "Returns the exact configured spelling of an approved name."
  def resolve(schemes, name) do
    if valid_name?(name) do
      key = String.downcase(name, :ascii)
      Enum.find(schemes, &(String.downcase(&1, :ascii) == key))
    end
  end

  @doc "Decodes a stored policy, disabling custom schemes if it is absent or invalid."
  def decode(value) when is_binary(value) do
    with {:ok, schemes} <- Jason.decode(value),
         {:ok, schemes} <- validate(schemes) do
      schemes
    else
      _ -> []
    end
  end

  def decode(_), do: []
end
