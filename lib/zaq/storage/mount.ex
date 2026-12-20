defmodule Zaq.Storage.Mount do
  @moduledoc """
  Persistent namespaces for Storage-owned filesystem roots.

  A mount's UUID names an immutable root descriptor. Callers resolve and verify
  that root from trusted Storage configuration before registering it; this module
  does not inspect the filesystem or infer ownership of legacy catalog entries.
  Display volume names and connector IDs do not create competing namespaces for
  the same verified root.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Zaq.Repo

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "storage_mounts" do
    field :root_path, :string

    timestamps(type: :utc_datetime)
  end

  @doc "Validates an immutable root descriptor; registering a different root creates another mount."
  def changeset(mount, attrs) do
    mount
    |> cast(attrs, [:root_path])
    |> update_change(:root_path, &normalize_root/1)
    |> validate_required([:root_path])
    |> validate_change(:root_path, fn :root_path, path ->
      cond do
        not valid_root?(path) -> [root_path: "must be an absolute Storage root"]
        mount.id && path != mount.root_path -> [root_path: "cannot change an existing mount"]
        true -> []
      end
    end)
    |> unique_constraint(:root_path)
  end

  @doc "Returns the persistent mount for a trusted absolute root without adopting catalog entries."
  @spec ensure(term()) :: {:ok, %__MODULE__{}} | {:error, term()}
  def ensure(root) do
    if valid_root?(root) do
      root = Path.expand(root)

      with {:ok, _mount} <-
             %__MODULE__{}
             |> changeset(%{root_path: root})
             |> Repo.insert(on_conflict: :nothing, conflict_target: :root_path) do
        {:ok, Repo.get_by!(__MODULE__, root_path: root)}
      end
    else
      {:error, :invalid_storage_root}
    end
  end

  defp normalize_root(root) do
    if valid_root?(root), do: Path.expand(root), else: root
  end

  defp valid_root?(root) do
    is_binary(root) and String.valid?(root) and Path.type(root) == :absolute and
      not String.contains?(root, <<0>>)
  end
end
