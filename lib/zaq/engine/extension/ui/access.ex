defmodule Zaq.Engine.Extension.UI.Access do
  @moduledoc false

  alias Zaq.Accounts.BOActor
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiRender, UiTarget}
  alias Zaq.Engine.Extension.UI.{Catalog, View}

  def request(actor, request, opts) do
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
        operator_scope: render.operator_scope,
        view_pid: opts[:view_pid],
        view_options:
          [overlay: surface == :drawer] ++ Keyword.take(catalog.placement, [:file_extensions])
      }

      result = Extension.ui_exchange(context, :render, render, opts)

      with :ok <- reauthorize(actor, owner, opts),
           {:ok, view} <- rendered_view(result),
           {:ok, validated} <-
             View.validate(view, catalog, scope.provider, mode, scope.view_options) do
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

    with {:ok, token, context, kind, message, reply_scope} <- Extension.ui_scope(reserve, opts),
         :ok <- reauthorize(actor, owner, opts) do
      result = Extension.ui_exchange(context, kind, message, [{:reply_scope, reply_scope} | opts])

      with :ok <- reauthorize(actor, owner, opts) do
        Extension.ui_scope({:complete, owner, instance, token, result}, opts)
      end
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

  defp reauthorize(actor, {user_id, _session, nonce} = owner, opts) do
    case BOActor.current_user(actor) do
      {:ok, %{id: ^user_id, bo_session_nonce: ^nonce, role: %{name: "super_admin"}}} ->
        :ok

      _ ->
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
