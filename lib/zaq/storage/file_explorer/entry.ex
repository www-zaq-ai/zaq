defmodule Zaq.Storage.FileExplorer.Entry do
  @moduledoc """
  One file or folder on a mounted storage volume, as read from disk.

  Mounted entries carry a catalog UUID and the verified mount namespace. `source`
  is their display locator, not their permission identity. Files that were never
  ingested use the same catalog as indexed files. Filesystem-only calls without a
  volume keep their path locator and do not claim a mounted identity.

  `type` is `:directory`, not `:folder`. Callers pattern-match `%{type: :directory}` to
  branch on it; `Zaq.Contracts.Record`'s `:folder` naming is applied by the data-source
  bridge when it maps an entry into a record.
  """

  @enforce_keys [:name, :type]
  defstruct [
    :id,
    :parent_id,
    :parent_revision,
    :ancestor_ids,
    :mount_id,
    :name,
    :type,
    :size,
    :modified_at,
    :volume,
    :relative_path,
    :source
  ]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          parent_id: String.t() | nil,
          parent_revision: String.t() | nil,
          ancestor_ids: [String.t()] | nil,
          mount_id: String.t() | nil,
          name: String.t(),
          type: :file | :directory,
          size: non_neg_integer() | nil,
          modified_at: DateTime.t() | nil,
          volume: String.t() | nil,
          relative_path: String.t() | nil,
          source: String.t() | nil
        }
end
