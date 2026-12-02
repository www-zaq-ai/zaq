defmodule Storybook.Ingestion.ModalShare do
  use PhoenixStorybook.Story, :component

  def function, do: &ZaqWeb.Components.DesignSystem.ModalShare.modal_share/1

  def description,
    do: "Share modal: searchable people/team access and shared permission chips for single and bulk editing."

  def variations do
    files =
      Enum.map(~w(strategy-2026.pdf forecast.xlsx notes.md photo.png plan.docx presentation.pptx), fn name ->
        %{name: name, path: "docs/#{name}", icon: nil,
          access: %{public?: false, direct_public?: false, inherited_public?: false}}
      end)

    common = %{
      share_modal_targets_options: [
        {"Alex Example", "person:1"},
        {"Team Alpha", "team:1"}
      ],
      share_modal_pending: [%{type: :team, id: 1, name: "Team Alpha", access_rights: ["read"]}]
    }

    mixed_files = files |> Enum.take(4) |> Enum.with_index() |> Enum.map(fn {file, index} ->
      %{file | access: %{public?: index < 2, direct_public?: index < 2, inherited_public?: false}}
    end)

    mixed_access = %{state: :mixed, total: 4, public_count: 2, direct_count: 2, inherited_count: 0, unknown_count: 0,
      sharing: [
        %{type: :person, id: 1, name: "Alex Example (alex@example.com)", file_count: 4,
          rights: [%{right: "read", count: 4, direct_count: 2, inherited_count: 2},
                   %{right: "write", count: 2, direct_count: 2, inherited_count: 0},
                   %{right: "update", count: 0, direct_count: 0, inherited_count: 0},
                   %{right: "delete", count: 0, direct_count: 0, inherited_count: 0}]},
        %{type: :team, id: 1, name: "team: Team Alpha", file_count: 2,
          rights: [%{right: "read", count: 2, direct_count: 0, inherited_count: 2}]}
      ]}
    public_files = Enum.map(mixed_files, &%{&1 | access: %{public?: true, direct_public?: true, inherited_public?: false}})

    bulk_variations =
      for {id, count} <- [bulk_one: 1, bulk_five: 5, bulk_scroll: 6] do
        %Variation{
          id: id,
          attributes: Map.merge(common, %{
            modal_name: "#{count} selected files",
            share_modal_bulk: true,
            share_modal_files: Enum.take(files, count),
            share_modal_bulk_access: %{state: :restricted, total: count, public_count: 0, direct_count: 0, inherited_count: 0, unknown_count: 0},
            share_modal_permissions: []
          })
        }
      end

    [
      %Variation{
        id: :default,
        attributes: Map.merge(common, %{
          modal_name: "strategy-2026.pdf",
          share_modal_permissions: [%{
            id: "1",
            person: %{full_name: "Alex Example", email: "alex@example.com"},
            team: nil,
            access_rights: ["read", "write"]
          }]
        })
      },
      %Variation{
        id: :bulk,
        attributes: Map.merge(common, %{
          modal_name: "3 selected files",
          share_modal_bulk: true,
          share_modal_files: Enum.take(files, 3),
          share_modal_bulk_access: %{state: :restricted, total: 3, public_count: 0, direct_count: 0, inherited_count: 0, unknown_count: 0},
          share_modal_permissions: [],
          share_modal_notice: "Add permissions to these files. Existing and inherited access stays unchanged. Folders are excluded."
        })
      },
      %Variation{
        id: :bulk_mixed,
        attributes: Map.merge(common, %{
          modal_name: "4 selected files", share_modal_bulk: true,
          share_modal_files: mixed_files, share_modal_bulk_access: mixed_access,
          share_modal_permissions: [], share_modal_pending: []
        })
      },
      %Variation{
        id: :bulk_shared_edit,
        attributes: Map.merge(common, %{
          modal_name: "4 selected files", share_modal_bulk: true,
          share_modal_files: mixed_files, share_modal_bulk_access: mixed_access,
          share_modal_permissions: [],
          share_modal_expanded_target: "person:1",
          share_modal_pending: [%{type: :person, id: 1, name: "Alex Example (alex@example.com)",
            access_rights: ["update"], remove_rights: ["write"]}]
        })
      },
      %Variation{
        id: :bulk_shared_search,
        attributes: Map.merge(common, %{
          modal_name: "4 selected files", share_modal_bulk: true,
          share_modal_files: mixed_files, share_modal_bulk_access: mixed_access,
          share_modal_permissions: [], share_modal_pending: [], share_modal_search: "Alex"
        })
      },
      %Variation{
        id: :bulk_public,
        attributes: Map.merge(common, %{
          modal_name: "4 selected files", share_modal_bulk: true,
          share_modal_files: public_files,
          share_modal_bulk_access: %{mixed_access | state: :public, public_count: 4, direct_count: 4},
          share_modal_is_public: true, share_modal_original_is_public: true,
          share_modal_permissions: [], share_modal_pending: []
        })
      },
      %Variation{
        id: :bulk_remove,
        attributes: Map.merge(common, %{
          modal_name: "4 selected files", share_modal_bulk: true,
          share_modal_files: mixed_files, share_modal_bulk_access: mixed_access,
          share_modal_public_change: :remove_public,
          share_modal_permissions: [], share_modal_pending: []
        })
      }
    ] ++ bulk_variations
  end
end
