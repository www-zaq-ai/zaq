defmodule Zaq.Engine.Extension.HttpCredentials.Schema do
  @moduledoc false

  def object(fields), do: Zoi.object(fields, unrecognized_keys: :error)

  def id, do: Zoi.integer() |> Zoi.min(1) |> Zoi.max(9_223_372_036_854_775_807)
  def name, do: Zoi.string() |> Zoi.min(2) |> Zoi.max(255)
  def scheme, do: Zoi.string() |> Zoi.min(1) |> Zoi.max(64)
  def hosts, do: Zoi.list(Zoi.string() |> Zoi.min(1) |> Zoi.max(254)) |> Zoi.min(1) |> Zoi.max(32)
  def token, do: Zoi.string() |> Zoi.max(8192) |> Zoi.regex(~r/\A[!-~]+\z/)

  def provider do
    object(%{
      id: id(),
      name: name(),
      authorization_scheme: scheme(),
      host_patterns: hosts(),
      enabled: Zoi.boolean()
    })
  end

  def credential, do: object(%{id: id(), name: name(), provider_id: id()})

  def page(item) do
    object(%{items: Zoi.list(item), next_after_id: id() |> Zoi.optional()})
  end

  def outcome(%Zoi.Types.Map{fields: fields}, errors) do
    fields
    |> Map.new(fn {key, schema} -> {key, Zoi.optional(schema)} end)
    |> Map.put(:error, Zoi.enum(errors) |> Zoi.optional())
    |> object()
  end

  def deletion(errors) do
    outcome(object(%{deleted: Zoi.boolean()}), [:not_found, :persistence_failed | errors])
  end
end
