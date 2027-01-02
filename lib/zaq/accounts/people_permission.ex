defmodule Zaq.Accounts.PeoplePermission do
  @moduledoc """
  A code-owned or Gateway-declared People permission.

  The source and key identify the permission. Availability records
  the last accepted declaration; callers also need current live authority.
  """

  use Ecto.Schema
  import Ecto.Changeset
  alias Zaq.Accounts.PeoplePermissionGrant
  alias Zaq.Contracts.ExternalPermission

  schema "people_permissions" do
    field :source, Ecto.Enum, values: [:native, :gateway]
    field :key, :string
    field :label, :string
    field :description, :string
    field :category, :string
    field :display_order, :integer
    field :available, :boolean

    timestamps(type: :utc_datetime)
  end

  @fields [:key, :label, :description, :category, :display_order, :available]

  def gateway_changeset(definition, attrs) do
    definition
    |> cast(attrs, @fields, empty_values: [])
    |> put_change(:source, :gateway)
    |> validate_required(@fields)
    |> validate_change(:key, fn :key, key ->
      if ExternalPermission.key?(key), do: [], else: [key: "is not a Gateway permission key"]
    end)
    |> validate_change(:label, &validate_text/2)
    |> validate_change(:description, &validate_text/2)
    |> validate_change(:category, &validate_text/2)
    |> validate_number(:display_order,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 4_294_967_295
    )
    |> unique_constraint([:source, :key])
  end

  @doc "Registers current code-owned definitions without changing existing permission IDs or grants."
  def sync_native(repo \\ Zaq.Repo) do
    repo.transact(fn -> sync_native_definitions(repo) end)
  end

  defp sync_native_definitions(repo) do
    PeoplePermissionGrant.permissions()
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, :ok}, fn {metadata, order}, success ->
      case persist_native(repo, metadata, order) do
        {:ok, _} -> {:cont, success}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp persist_native(repo, metadata, order) do
    %__MODULE__{}
    |> change(
      source: :native,
      key: Atom.to_string(metadata.permission),
      label: metadata.label,
      description: "",
      category: "People",
      display_order: order,
      available: true
    )
    |> repo.insert(
      conflict_target: [:source, :key],
      on_conflict: {:replace, [:label, :description, :category, :display_order, :updated_at]}
    )
  end

  defp validate_text(field, value) do
    if ExternalPermission.text?(field, value), do: [], else: [{field, "is not valid plain text"}]
  end
end
