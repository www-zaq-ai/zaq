defmodule Zaq.Accounts.PeoplePermissionGrant do
  @moduledoc """
  Explicit People capability grant for one team, including Everyone.
  The code-owned vocabulary remains the native caller contract.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @permissions [
    %{permission: :access_profile, label: "Access profile"},
    %{permission: :edit_profile, label: "Edit profile"},
    %{permission: :manage_credentials, label: "Manage credentials"},
    %{permission: :access_message_history, label: "Access message history"},
    %{permission: :share_conversations, label: "Share conversations"}
  ]
  @type t :: %__MODULE__{}
  @type permission ::
          :access_profile
          | :edit_profile
          | :manage_credentials
          | :access_message_history
          | :share_conversations

  schema "people_permission_grants" do
    field :scope_type, :string
    belongs_to :scope, Zaq.Accounts.Team
    belongs_to :definition, Zaq.Accounts.PeoplePermission, foreign_key: :permission_id
    field :permission, :string, virtual: true
    timestamps(type: :utc_datetime)
  end

  @doc "Ordered capability metadata for the matrix and permission consumers."
  @spec permissions() :: [map()]
  def permissions, do: @permissions

  @doc "Casts only known atoms or exact storage strings; never creates atoms."
  @spec cast_permission(term()) :: {:ok, permission()} | {:error, :invalid_permission}
  for %{permission: permission} <- @permissions do
    def cast_permission(unquote(permission)), do: {:ok, unquote(permission)}
    def cast_permission(unquote(Atom.to_string(permission))), do: {:ok, unquote(permission)}
  end

  def cast_permission(_), do: {:error, :invalid_permission}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:scope_type, :scope_id, :permission_id])
    |> validate_required([:scope_type, :permission_id])
    |> validate_inclusion(:scope_type, ["team"])
    |> validate_scope_id()
    |> check_constraint(:scope_type, name: :people_permission_grants_scope_type_check)
    |> check_constraint(:scope_id, name: :people_permission_grants_scope_id_check)
    |> foreign_key_constraint(:scope_id, name: :people_permission_grants_scope_id_fkey)
    |> foreign_key_constraint(:permission_id)
    |> unique_constraint([:scope_id, :permission_id],
      name: :people_permission_grants_definition_unique
    )
  end

  defp validate_scope_id(changeset) do
    case {get_field(changeset, :scope_type), get_field(changeset, :scope_id)} do
      {"team", _} -> validate_required(changeset, [:scope_id])
      _ -> changeset
    end
  end
end
