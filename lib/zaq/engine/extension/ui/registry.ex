defmodule Zaq.Engine.Extension.UI.Registry do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiVersionedKey

  @max_profiles 64
  @max_key_bytes 128

  @body %{"body" => {:required, 0, :many}}
  @panel Map.merge(@body, %{"header" => {:optional, 0, :many}, "footer" => {:optional, 0, :many}})
  @field %{kind: :field, content: :field}
  @single_choice Map.merge(@field, %{binding: :single_choice})
  @boolean Map.merge(@field, %{binding: :boolean})
  @button %{kind: :button, content: :label}

  @profiles %{
    "zaq.group.stack" => %{kind: :stack, regions: @body},
    "zaq.group.row" => %{kind: :row, regions: @body},
    "zaq.group.grid" => %{kind: :grid, regions: @body},
    "zaq.group.section" => %{kind: :section, content: :optional_label, regions: @panel},
    "zaq.group.card" => %{kind: :card, content: :optional_label, regions: @panel},
    "zaq.group.key-value" => %{kind: :key_value, regions: %{"body" => {:required, 1, :many}}},
    "zaq.group.table-row" => %{kind: :table_row, regions: %{"cells" => {:required, 1, 16}}},
    "zaq.group.pagination" => %{
      kind: :pagination,
      regions: %{"body" => {:required, 1, :many}}
    },
    "zaq.group.accordion" => %{
      kind: :accordion,
      content: :optional_label,
      regions: Map.put(@body, "header", {:required, 1, 1})
    },
    "zaq.display.text" => %{kind: :display, content: :scalar},
    "zaq.display.heading" => %{kind: :display, content: :text},
    "zaq.display.badge" => %{kind: :display, content: :badge},
    "zaq.display.notice" => %{kind: :display, content: :notice},
    "zaq.display.icon" => %{kind: :display, content: :icon},
    "zaq.display.divider" => %{kind: :display},
    "zaq.field.text" => Map.merge(@field, %{binding: :text}),
    "zaq.field.textarea" => Map.merge(@field, %{binding: :text}),
    "zaq.field.number" => Map.merge(@field, %{binding: :number}),
    "zaq.field.date" => Map.merge(@field, %{binding: :date}),
    "zaq.field.checkbox" => @boolean,
    "zaq.field.switch" => @boolean,
    "zaq.field.password" => Map.merge(@field, %{binding: :password, protection: :required}),
    "zaq.field.radio" => @single_choice,
    "zaq.field.select" => @single_choice,
    "zaq.field.searchable-select" => @single_choice,
    "zaq.field.multiselect" => Map.merge(@field, %{binding: :multi_choice}),
    "zaq.field.segmented-radio" => @single_choice,
    "zaq.field.file" => Map.merge(@field, %{binding: :file}),
    "zaq.form.standard" => %{
      kind: :form,
      content: :optional_label,
      regions: Map.put(@panel, "body", {:required, 1, :many})
    },
    "zaq.table.native" => %{
      kind: :table,
      content: :optional_label,
      regions: Map.put(@panel, "header", {:required, 1, 1})
    },
    "zaq.link.named" => %{kind: :link, content: :label},
    "zaq.button.standard" => @button,
    "zaq.button.primary" => @button,
    "zaq.button.secondary" => @button,
    "zaq.button.destructive" => Map.put(@button, :mutate_only, true)
  }

  @protected_text_profiles ~w(zaq.field.text zaq.field.textarea)

  @type region_rule :: {:required | :optional, non_neg_integer(), pos_integer() | :many}
  @type profile :: %{
          required(:kind) => atom(),
          required(:version) => pos_integer(),
          optional(:content) => atom(),
          optional(:binding) => atom(),
          optional(:protection) => :required | :requested,
          optional(:mutate_only) => true,
          optional(:regions) => %{String.t() => region_rule()}
        }
  @opaque t :: %{String.t() => profile()}

  @doc "Validates host offers and selects at most one exact, offered version per key."
  @spec select([UiVersionedKey.t()], [UiVersionedKey.t()]) ::
          {:ok, t()} | {:error, :invalid_renderer_offer | :invalid_renderer_selection}
  def select(offers, selected) when is_list(offers) and is_list(selected) do
    with {:ok, offered_profiles} <- index_offers(offers) do
      select_profiles(selected, offered_profiles)
    end
  end

  @doc "Finds the profile selected for a node's renderer key."
  @spec fetch(t(), String.t()) :: {:ok, profile()} | :error
  def fetch(registry, key) when is_binary(key) and byte_size(key) <= @max_key_bytes,
    do: Map.fetch(registry, key)

  def fetch(_registry, _key), do: :error

  defp index_offers(offers) do
    if Enum.count_until(offers, @max_profiles + 1) > @max_profiles do
      {:error, :invalid_renderer_offer}
    else
      Enum.reduce_while(offers, {:ok, %{}}, &index_offer/2)
    end
  end

  defp index_offer(%UiVersionedKey{key: key, version: version}, {:ok, profiles})
       when is_binary(key) and byte_size(key) <= @max_key_bytes do
    pair = {key, version}

    with false <- Map.has_key?(profiles, pair),
         {:ok, profile} <- profile(key, version) do
      {:cont, {:ok, Map.put(profiles, pair, Map.put(profile, :version, version))}}
    else
      _invalid_offer -> {:halt, {:error, :invalid_renderer_offer}}
    end
  end

  defp index_offer(_offer, _profiles), do: {:halt, {:error, :invalid_renderer_offer}}

  defp select_profiles(selected, offers) do
    if Enum.count_until(selected, @max_profiles + 1) > @max_profiles do
      {:error, :invalid_renderer_selection}
    else
      Enum.reduce_while(selected, {:ok, %{}}, fn selection, registry ->
        select_profile(selection, offers, registry)
      end)
    end
  end

  defp select_profile(%UiVersionedKey{key: key, version: version}, offers, {:ok, registry}) do
    with false <- Map.has_key?(registry, key),
         {:ok, profile} <- Map.fetch(offers, {key, version}) do
      {:cont, {:ok, Map.put(registry, key, profile)}}
    else
      _invalid_selection -> {:halt, {:error, :invalid_renderer_selection}}
    end
  end

  defp select_profile(_selection, _offers, _registry),
    do: {:halt, {:error, :invalid_renderer_selection}}

  defp profile(key, 1), do: Map.fetch(@profiles, key)

  defp profile(key, 2) when key in @protected_text_profiles,
    do: {:ok, Map.put(Map.fetch!(@profiles, key), :protection, :requested)}

  defp profile(_key, _version), do: :error
end
