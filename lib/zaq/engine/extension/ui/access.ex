defmodule Zaq.Engine.Extension.UI.Access do
  @moduledoc false

  alias Zaq.Accounts.BOActor
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiRender, UiTarget}
  alias Zaq.Engine.Extension.UI.{Catalog, View}

  @render_retry_delays [20, 40, 80, 160]

  def request(actor, %{operation: :render} = request, opts) do
    retry_render(fn -> authorized_request(actor, request, opts) end, @render_retry_delays)
  end

  def request(actor, request, opts) do
    authorized_request(actor, request, opts)
  end

  defp authorized_request(actor, request, opts) do
    runtime = Keyword.take(opts, [:server, :view_pid])

    with true <- opts[:confidential] == true,
         {:ok, owner} <- owner(actor),
         :ok <- reauthorize(actor, owner, runtime) do
      dispatch(request, actor, owner, runtime)
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp owner(%{user_id: user_id, bo_session_nonce: nonce, ui_session: session})
       when is_integer(user_id) and user_id > 0 do
    case Ecto.UUID.cast(session) do
      {:ok, session_id} -> {:ok, {user_id, session_id, nonce}}
      :error -> {:error, :unauthorized}
    end
  end

  defp owner(_actor), do: {:error, :unauthorized}

  defp dispatch(%{operation: :catalog}, _actor, _owner, opts), do: Extension.ui_catalog(opts)

  defp dispatch(
         %{operation: :render, surface: surface} = request,
         actor,
         owner,
         opts
       ) do
    with {:ok, context, catalog} <- Extension.ui_catalog(opts),
         {:ok, target, mode, operator_scope} <-
           render_target(request, owner, context, catalog, opts),
         {:ok, locale} <- locale(request) do
      render = %UiRender{
        manifest_revision: catalog.revision,
        operator_scope: operator_scope,
        target: target,
        locale: locale
      }

      scope = %{
        context: context,
        provider: target.provider_id,
        mode: mode,
        surface: surface,
        render: render,
        operator_scope: render.operator_scope,
        view_pid: opts[:view_pid],
        view_options:
          [overlay: surface == :drawer] ++ Keyword.take(catalog.placement, [:file_extensions])
      }

      result = Extension.ui_exchange(context, :render, render, opts)

      with :ok <- reauthorize(actor, owner, opts),
           {:ok, view} <- rendered_view(result),
           {:ok, validated} <- validate_view(view, catalog, scope, opts) do
        Extension.ui_scope({:open, owner, scope, validated}, opts)
      end
    end
  end

  defp dispatch(
         %{operation: :interact, instance: instance, gesture: gesture} = request,
         actor,
         owner,
         opts
       ) do
    reserve = {:reserve, owner, instance, gesture, Map.get(request, :submission)}

    case Extension.ui_scope(reserve, opts) do
      {:ok, :provider, token} ->
        provider_call(actor, owner, instance, token, opts)

      {:ok, _, _, _, _, _} = interaction ->
        ui_interaction(actor, owner, instance, interaction, opts)

      {:error, _} = error ->
        error
    end
  end

  defp dispatch(
         %{operation: :table, instance: instance, table: table, page: page},
         actor,
         owner,
         opts
       ) do
    with {:ok, :provider, token} <-
           Extension.ui_scope({:reserve_table, owner, instance, table, page}, opts) do
      provider_call(actor, owner, instance, token, opts)
    end
  end

  defp dispatch(%{operation: :close, instance: instance}, _actor, owner, opts),
    do: Extension.ui_scope({:close, owner, instance}, opts)

  defp dispatch(
         %{operation: :cancel_confirmation, instance: instance, token: token},
         _actor,
         owner,
         opts
       ),
       do: Extension.ui_scope({:cancel_confirmation, owner, instance, token}, opts)

  defp dispatch(_request, _actor, _owner, _opts), do: {:error, :invalid_argument}

  defp ui_interaction(
         actor,
         owner,
         instance,
         {:ok, token, context, kind, message, reply_scope},
         opts
       ) do
    with :ok <- reauthorize(actor, owner, opts),
         result =
           Extension.ui_exchange(context, kind, message, [{:reply_scope, reply_scope} | opts]),
         result = recover_form(result, actor, owner, instance, token, opts),
         :ok <- reauthorize(actor, owner, opts) do
      Extension.ui_scope({:complete, owner, instance, token, result}, opts)
    end
  end

  defp recover_form(
         {:ok, %{effect: {:validation_present, true}} = reply} = result,
         actor,
         owner,
         instance,
         token,
         opts
       ) do
    render = fn -> recovery_view(actor, owner, instance, token, opts) end

    case retry_render(render, @render_retry_delays) do
      {:ok, %{effect: {:view, view}}} ->
        {:ok, %{reply | effect: {:replacement, view}}}

      {:ok, %{effect: {:error_code, code}}}
      when code in [:ERROR_CODE_DENIED, :ERROR_CODE_STALE] ->
        {:ok, %{reply | fields: [], effect: {:error_code, code}}}

      {:error, :stale} ->
        {:ok, %{reply | fields: [], effect: {:error_code, :ERROR_CODE_STALE}}}

      _ ->
        result
    end
  end

  defp recover_form(result, _actor, _owner, _instance, _token, _opts), do: result

  defp recovery_view(actor, owner, instance, token, opts) do
    with :ok <- reauthorize(actor, owner, opts),
         {:ok, context, render} <-
           Extension.ui_scope({:recovery_render, owner, instance, token}, opts) do
      Extension.ui_exchange(context, :render, render, opts)
    end
  end

  # :busy means the stream declined the render before it was sent.
  defp retry_render(render, delays) do
    case {render.(), delays} do
      {{:error, :busy}, [delay | rest]} ->
        Process.sleep(delay)
        retry_render(render, rest)

      {result, _} ->
        result
    end
  end

  defp validate_view(%{action_bindings: nil} = view, catalog, scope, _opts),
    do: View.validate(view, catalog, scope.provider, scope.mode, scope.view_options)

  defp validate_view(view, catalog, scope, opts) do
    with {:ok, snapshot} <- Extension.ui_scope({:provider_snapshot, scope.context}, opts) do
      View.validate(
        view,
        catalog,
        scope.provider,
        scope.mode,
        [provider_snapshot: snapshot] ++ scope.view_options
      )
    end
  end

  defp provider_call(actor, owner, instance, token, opts) do
    with :ok <- reauthorize(actor, owner, opts) do
      result = Extension.ui_provider_execute(actor, owner, instance, token, opts)

      with :ok <- reauthorize(actor, owner, opts),
           {:recover, reply} <-
             Extension.ui_scope({:complete_provider, actor, owner, instance, token, result}, opts),
           recovered = recover_form({:ok, reply}, actor, owner, instance, token, opts),
           :ok <- reauthorize(actor, owner, opts) do
        Extension.ui_scope(
          {:complete_provider, actor, owner, instance, token, {:recovered, recovered}},
          opts
        )
      end
    end
  end

  def authorized?(actor, {user_id, _session, nonce} = owner) do
    owner(actor) == {:ok, owner} and
      match?(
        {:ok, %{id: ^user_id, bo_session_nonce: ^nonce, role: %{name: "super_admin"}}},
        BOActor.current_user(actor)
      )
  end

  defp reauthorize(actor, owner, opts) do
    if authorized?(actor, owner) do
      :ok
    else
      Extension.ui_scope({:revoke, owner}, opts)
      {:error, :unauthorized}
    end
  end

  defp render_target(
         %{surface: :drawer, parent: parent, grant: grant},
         owner,
         context,
         _catalog,
         opts
       ) do
    case Extension.ui_scope({:take_drawer, owner, parent, grant}, opts) do
      {:ok, target, mode, operator_scope, ^context} -> {:ok, target, mode, operator_scope}
      _ -> {:error, :stale}
    end
  end

  defp render_target(
         %{surface: surface, target: %UiTarget{} = target},
         _owner,
         _context,
         catalog,
         _opts
       ) do
    with {:ok, declaration} <- Catalog.resolve(catalog, target.provider_id, target),
         {:ok, mode} <- surface_mode(surface, declaration, catalog.placement) do
      {:ok, target, mode, Ecto.UUID.generate()}
    end
  end

  defp render_target(_request, _owner, _context, _catalog, _opts), do: {:error, :invalid_argument}

  defp rendered_view({:ok, %{effect: {:view, view}}}), do: {:ok, view}

  defp rendered_view({:ok, %{effect: {:error_code, code}}}), do: {:error, code}
  defp rendered_view({:error, _} = error), do: error

  defp surface_mode(:page, %{role: :DECLARATION_ROLE_PAGE}, _placement), do: {:ok, :editable}

  defp surface_mode({:slot, key}, %{slot: %{key: key}}, placement) do
    cond do
      key in Keyword.get(placement, :drawer_slots, []) -> {:error, :denied}
      key in Keyword.get(placement, :editable_slots, []) -> {:ok, :editable}
      true -> {:ok, :read_only}
    end
  end

  defp surface_mode(:drawer, %{slot: %{key: key}}, placement) do
    if key in Keyword.get(placement, :drawer_slots, []),
      do: {:ok, :read_only},
      else: {:error, :denied}
  end

  defp surface_mode(_surface, _declaration, _placement), do: {:error, :denied}

  defp locale(request) do
    case Map.get(request, :locale, "en") do
      value when is_binary(value) and byte_size(value) in 1..36 ->
        if Regex.match?(~r/\A[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*\z/, value),
          do: {:ok, value},
          else: {:error, :invalid_argument}

      _ ->
        {:error, :invalid_argument}
    end
  end
end
