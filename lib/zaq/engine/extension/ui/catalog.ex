defmodule Zaq.Engine.Extension.UI.Catalog do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiArgument,
    UiDeclaration,
    UiDiscover,
    UiManifest,
    UiProvider,
    UiTarget,
    UiVersionedKey
  }

  alias Zaq.Engine.Extension.UI.{Binding, Fields, Registry, Value}

  @max_providers 16
  @max_declarations 64
  @max_slots 64
  @max_parameters 32
  @max_permission_keys 32
  @config_tab_slot "system-config.tabs"
  @contribution :DECLARATION_ROLE_CONTRIBUTION
  @page :DECLARATION_ROLE_PAGE
  @menu :DECLARATION_ROLE_MENU
  @config_tab :DECLARATION_ROLE_CONFIG_TAB
  @target_roles %{contribution_id: @contribution, page_id: @page}
  @role_fields %{
    @contribution => [:slot, :parameters],
    @page => [:title, :parameters],
    @menu => [:label, :page_id, :section_key, :icon_key],
    @config_tab => [:label, :contribution_id]
  }

  @enforce_keys [:revision, :renderers, :providers, :declarations, :icon_keys]
  defstruct [:revision, :renderers, :providers, :declarations, :icon_keys, placement: []]

  @type t :: %__MODULE__{
          revision: binary(),
          renderers: Registry.t(),
          providers: [UiProvider.t()],
          declarations: %{{String.t(), atom(), String.t()} => UiDeclaration.t()},
          icon_keys: [String.t()],
          placement: keyword()
        }

  @doc "Validates the entire catalog using the offers and placement policy for this exchange."
  @spec validate(UiManifest.t(), UiDiscover.t(), keyword()) :: {:ok, t()} | {:error, atom()}
  def validate(%UiManifest{} = manifest, %UiDiscover{} = discover, placement) do
    with true <- Value.opaque_id?(manifest.manifest_revision),
         true <- Enum.count_until(discover.slots, @max_slots + 1) <= @max_slots,
         {:ok, renderers} <-
           Registry.select(discover.renderer_offers, manifest.selected_renderers),
         {:ok, menu_placement} <- menu_placement(discover, placement),
         {:ok, declarations} <-
           index_providers(manifest.providers, discover.slots, menu_placement),
         :ok <- validate_references(declarations) do
      {:ok,
       %__MODULE__{
         revision: manifest.manifest_revision,
         renderers: renderers,
         providers: manifest.providers,
         declarations: declarations,
         icon_keys: Keyword.get(placement, :icons, []),
         placement: Keyword.take(placement, [:editable_slots, :drawer_slots, :file_extensions])
       }}
    else
      false -> {:error, :invalid_manifest}
      {:error, _reason} = error -> error
    end
  end

  @doc "Resolves a same-provider destination and checks public arguments without granting access."
  @spec resolve(t(), String.t(), UiTarget.t()) ::
          {:ok, UiDeclaration.t()} | {:error, :invalid_target}
  def resolve(%__MODULE__{} = catalog, provider_id, %UiTarget{provider_id: provider_id} = target) do
    with {destination, id} <- target.destination,
         {:ok, role} <- Map.fetch(@target_roles, destination),
         {:ok, declaration} <- Map.fetch(catalog.declarations, {provider_id, role, id}),
         true <- valid_arguments?(target.parameters, declaration.parameters) do
      {:ok, declaration}
    else
      _invalid_target -> {:error, :invalid_target}
    end
  end

  def resolve(_catalog, _provider_id, _target), do: {:error, :invalid_target}

  defp menu_placement(%UiDiscover{menu_section_keys: [], menu_icon_keys: []}, placement) do
    sections = Enum.filter(Keyword.get(placement, :sections, []), &(&1 == "system"))
    icons = Enum.filter(Keyword.get(placement, :icons, []), &(&1 == "settings"))
    {:ok, Keyword.merge(placement, menu_sections: sections, menu_icons: icons)}
  end

  defp menu_placement(%UiDiscover{menu_section_keys: sections, menu_icon_keys: icons}, placement)
       when sections != [] and icons != [] do
    {:ok, Keyword.merge(placement, menu_sections: sections, menu_icons: icons)}
  end

  defp menu_placement(%UiDiscover{}, _placement), do: {:error, :invalid_manifest}

  defp index_providers(providers, slots, placement) do
    with count when count <= @max_providers <- Enum.count_until(providers, @max_providers + 1),
         {:ok, indexed, _seen} <-
           Enum.reduce_while(
             providers,
             {:ok, %{}, MapSet.new()},
             &index_provider(&1, &2, slots, placement)
           ) do
      {:ok, indexed}
    else
      {:error, _reason} = error -> error
      _too_many_providers -> {:error, :invalid_manifest}
    end
  end

  defp index_provider(
         %UiProvider{provider_id: id} = provider,
         {:ok, indexed, seen},
         slots,
         placement
       ) do
    with true <- Value.identifier?(id) and not MapSet.member?(seen, id),
         true <- valid_permissions?(provider.permission_keys),
         {:ok, indexed} <- index_declarations(provider, indexed, slots, placement) do
      {:cont, {:ok, indexed, MapSet.put(seen, id)}}
    else
      {:error, _reason} = error -> {:halt, error}
      false -> {:halt, {:error, :invalid_manifest}}
    end
  end

  defp index_provider(_provider, _index, _slots, _placement),
    do: {:halt, {:error, :invalid_manifest}}

  defp valid_permissions?(keys),
    do:
      Enum.count_until(keys, @max_permission_keys + 1) <= @max_permission_keys and
        Enum.all?(keys, &Value.identifier?/1)

  defp index_declarations(provider, indexed, slots, placement) do
    remaining = @max_declarations - map_size(indexed)

    if Enum.count_until(provider.declarations, remaining + 1) > remaining do
      {:error, :invalid_manifest}
    else
      Enum.reduce_while(
        provider.declarations,
        {:ok, indexed},
        &index_declaration(&1, &2, provider.provider_id, slots, placement)
      )
    end
  end

  defp index_declaration(declaration, {:ok, indexed}, provider_id, slots, placement) do
    key = {provider_id, declaration.role, declaration.id}

    if not Map.has_key?(indexed, key) and valid_declaration?(declaration, slots, placement) do
      {:cont, {:ok, Map.put(indexed, key, declaration)}}
    else
      {:halt, {:error, :invalid_declaration}}
    end
  end

  defp valid_declaration?(declaration, slots, placement) do
    with true <- Value.identifier?(declaration.id),
         {:ok, allowed} <- Map.fetch(@role_fields, declaration.role),
         true <- Fields.only?(declaration, [:role, :id | allowed]) do
      valid_role?(declaration, slots, placement)
    else
      _invalid_declaration -> false
    end
  end

  defp valid_role?(
         %{role: @contribution, slot: %UiVersionedKey{} = slot} = declaration,
         slots,
         placement
       ) do
    Enum.any?(slots, &(&1.key == slot.key and &1.version == slot.version)) and
      valid_parameters?(declaration.parameters) and
      (slot.key not in Keyword.get(placement, :static_slots, []) or
         not required_arguments?(declaration))
  end

  defp valid_role?(%{role: @page} = declaration, _slots, _placement),
    do: Value.label?(declaration.title) and valid_parameters?(declaration.parameters)

  defp valid_role?(%{role: @menu} = declaration, _slots, placement) do
    Value.label?(declaration.label) and Value.identifier?(declaration.page_id) and
      optional_placement?(declaration.section_key, placement, :menu_sections) and
      optional_placement?(declaration.icon_key, placement, :menu_icons)
  end

  defp valid_role?(%{role: @config_tab} = declaration, _slots, _placement),
    do: Value.label?(declaration.label) and Value.identifier?(declaration.contribution_id)

  defp valid_role?(_declaration, _slots, _placement), do: false

  defp optional_placement?(nil, _placement, _key), do: true

  defp optional_placement?(value, placement, key),
    do: value in Keyword.get(placement, key, [])

  defp valid_parameters?(parameters) do
    count = Enum.count_until(parameters, @max_parameters + 1)

    count <= @max_parameters and Enum.all?(parameters, &(Binding.validate_parameter(&1) == :ok)) and
      MapSet.size(MapSet.new(parameters, & &1.id)) == count
  end

  defp required_arguments?(declaration),
    do: Enum.any?(declaration.parameters, &(&1.required == true))

  defp validate_references(declarations) do
    if Enum.all?(declarations, &valid_reference?(&1, declarations)),
      do: :ok,
      else: {:error, :invalid_declaration}
  end

  defp valid_reference?({{provider, @menu, _id}, declaration}, declarations) do
    case Map.fetch(declarations, {provider, @page, declaration.page_id}) do
      {:ok, page} -> not required_arguments?(page)
      :error -> false
    end
  end

  defp valid_reference?({{provider, @config_tab, _id}, declaration}, declarations) do
    case Map.fetch(declarations, {provider, @contribution, declaration.contribution_id}) do
      {:ok, %{slot: %{key: @config_tab_slot}} = contribution} ->
        not required_arguments?(contribution)

      _invalid_reference ->
        false
    end
  end

  defp valid_reference?(_declaration, _declarations), do: true

  defp valid_arguments?(arguments, parameters) when is_list(arguments) do
    count = Enum.count_until(arguments, @max_parameters + 1)

    if count <= @max_parameters and Enum.all?(arguments, &is_struct(&1, UiArgument)) do
      by_id = Map.new(parameters, &{&1.id, &1})
      ids = MapSet.new(arguments, & &1.id)

      MapSet.size(ids) == count and Enum.all?(arguments, &valid_argument?(&1, by_id)) and
        Enum.all?(parameters, &(&1.required != true or MapSet.member?(ids, &1.id)))
    else
      false
    end
  end

  defp valid_arguments?(_arguments, _parameters), do: false

  defp valid_argument?(%UiArgument{id: id, value: value}, parameters) do
    with {:ok, parameter} <- Map.fetch(parameters, id),
         {:ok, {kind, _scalar}} <- Value.scalar(value) do
      kind == parameter.value_kind
    else
      _invalid_argument -> false
    end
  end
end
