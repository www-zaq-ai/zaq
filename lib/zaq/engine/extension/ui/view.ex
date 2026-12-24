defmodule Zaq.Engine.Extension.UI.View do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiControl, UiTarget, UiView}

  alias Zaq.Engine.Extension.UI.{
    Binding,
    Catalog,
    Composition,
    Content,
    Fields,
    Form,
    Value,
    ViewGraph
  }

  @node_fields [:node_id, :renderer_key, :regions]
  @node_capabilities %{
    field: [:binding],
    button: [:control],
    link: [:target],
    grid: [:grid_columns]
  }

  @enforce_keys [:wire, :graph, :controls, :forms]
  defstruct [:wire, :graph, :controls, :forms]

  @type control_entry :: %{
          node_id: pos_integer(),
          control: UiControl.t(),
          form_id: pos_integer() | nil,
          read_only?: boolean()
        }
  @type t :: %__MODULE__{
          wire: UiView.t(),
          graph: ViewGraph.t(),
          controls: %{binary() => control_entry()},
          forms: %{pos_integer() => Form.t()}
        }

  @doc """
  Validates all descendants under the host's chosen mode and records form
  ownership and inherited restrictions for later authorization.
  """
  @spec validate(UiView.t(), Catalog.t(), String.t(), :editable | :read_only, keyword()) ::
          {:ok, t()} | {:error, atom()}
  def validate(%UiView{} = view, %Catalog{} = catalog, provider_id, mode, opts)
      when mode in [:editable, :read_only] do
    with :ok <- validate_identity(view, catalog, provider_id),
         {:ok, graph} <- ViewGraph.build(view, catalog.renderers),
         {:ok, scopes} <- validate_scopes(graph, catalog, provider_id, mode, opts),
         {:ok, forms} <- build_forms(scopes.forms),
         true <- Enum.all?(scopes.controls, &matching_submit_mode?(&1, forms)) do
      {:ok, %__MODULE__{wire: view, graph: graph, controls: scopes.controls, forms: forms}}
    else
      false -> {:error, :invalid_form}
      {:error, _reason} = error -> error
    end
  end

  defp validate_identity(view, catalog, provider_id) do
    if view.manifest_revision == catalog.revision and Value.opaque_id?(view.view_handle) and
         Value.opaque_id?(view.view_revision) and
         Enum.any?(catalog.providers, &(&1.provider_id == provider_id)) do
      :ok
    else
      {:error, :invalid_view}
    end
  end

  defp validate_scopes(graph, catalog, provider_id, mode, opts) do
    context = %{region: :general, form_id: nil, read_only?: mode == :read_only}

    environment = %{
      graph: graph,
      catalog: catalog,
      provider_id: provider_id,
      file_extensions: Keyword.get(opts, :file_extensions, [])
    }

    validate_node(graph.root_id, context, %{forms: %{}, controls: %{}}, environment)
  end

  defp validate_node(id, context, scopes, environment) do
    entry = Map.fetch!(environment.graph.nodes, id)

    with :ok <- Composition.validate(entry, environment.graph, context),
         :ok <- validate_capabilities(entry, environment.catalog.icon_keys),
         {:ok, context, scopes} <- bind_node(entry, context, scopes, environment) do
      validate_regions(entry, context, scopes, environment)
    end
  end

  defp validate_capabilities(%{node: node, profile: profile}, icons) do
    allowed = @node_fields ++ Map.get(@node_capabilities, profile.kind, [])
    allowed = if Map.has_key?(profile, :content), do: [:content | allowed], else: allowed

    if Fields.only?(node, allowed) and valid_grid?(node, profile) do
      Content.validate(node.content, Map.get(profile, :content), icons)
    else
      {:error, :forbidden_capability}
    end
  end

  defp valid_grid?(node, %{kind: :grid}), do: node.grid_columns in [nil, 2, 3, 4]
  defp valid_grid?(_node, _profile), do: true

  defp bind_node(%{profile: %{kind: :form}, node: node}, context, scopes, _environment) do
    if is_nil(context.form_id) do
      forms = Map.put(scopes.forms, node.node_id, [])
      {:ok, %{context | form_id: node.node_id}, %{scopes | forms: forms}}
    else
      {:error, :invalid_form}
    end
  end

  defp bind_node(%{profile: %{kind: :field} = profile, node: node}, context, scopes, environment) do
    with {:ok, bindings} <- Map.fetch(scopes.forms, context.form_id),
         {:ok, binding} <- Binding.validate(node.binding, profile, environment.file_extensions) do
      forms = Map.put(scopes.forms, context.form_id, [binding | bindings])
      {:ok, context, %{scopes | forms: forms}}
    else
      :error -> {:error, :invalid_form}
      {:error, _reason} = error -> error
    end
  end

  defp bind_node(
         %{profile: %{kind: :button} = profile, node: node},
         context,
         scopes,
         _environment
       ) do
    with %UiControl{control_handle: handle} = control <- node.control,
         true <- Value.opaque_id?(handle) and valid_control?(control, profile),
         false <- Map.has_key?(scopes.controls, handle) do
      entry = %{
        node_id: node.node_id,
        control: control,
        form_id: context.form_id,
        read_only?: context.read_only?
      }

      {:ok, context, %{scopes | controls: Map.put(scopes.controls, handle, entry)}}
    else
      _invalid_control -> {:error, :invalid_control}
    end
  end

  defp bind_node(%{profile: %{kind: :link}, node: node}, context, scopes, environment) do
    with %UiTarget{destination: {:page_id, _id}} = target <- node.target,
         {:ok, _page} <- Catalog.resolve(environment.catalog, environment.provider_id, target) do
      {:ok, context, scopes}
    else
      _invalid_target -> {:error, :invalid_target}
    end
  end

  defp bind_node(_entry, context, scopes, _environment), do: {:ok, context, scopes}

  defp valid_control?(%{action: :READ, submit: :NO_SUBMISSION}, profile),
    do: not Map.get(profile, :mutate_only, false)

  defp valid_control?(%{action: :MUTATE, submit: mode}, _profile),
    do: mode in [:NO_SUBMISSION, :FORM_VALUES, :FORM_FILE]

  defp valid_control?(_control, _profile), do: false

  defp validate_regions(entry, context, scopes, environment) do
    Enum.reduce_while(entry.node.regions, {:ok, scopes}, fn region, {:ok, scopes} ->
      child_context = Composition.child_context(entry, region.name, context)

      case validate_children(region.child_ids, child_context, scopes, environment) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp validate_children(ids, context, scopes, environment) do
    Enum.reduce_while(ids, {:ok, scopes}, fn id, {:ok, scopes} ->
      case validate_node(id, context, scopes, environment) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp build_forms(forms) do
    Enum.reduce_while(forms, {:ok, %{}}, fn {id, bindings}, {:ok, indexed} ->
      case Form.build(bindings) do
        {:ok, form} -> {:cont, {:ok, Map.put(indexed, id, form)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp matching_submit_mode?({_handle, %{control: %{submit: :NO_SUBMISSION}}}, _forms), do: true

  defp matching_submit_mode?({_handle, %{control: %{submit: submit}, form_id: form_id}}, forms),
    do: match?({:ok, %Form{submit: ^submit}}, Map.fetch(forms, form_id))
end
