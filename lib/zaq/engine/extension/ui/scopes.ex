defmodule Zaq.Engine.Extension.UI.Scopes do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiInteract
  alias Zaq.Engine.Extension.UI.{Catalog, Form, Reply, View}

  @max_views 64
  @lifetime_ms 300_000

  def open(scopes, owner, scope, %View{} = view) do
    scopes = prune(scopes)

    if map_size(scopes) < @max_views do
      id = Ecto.UUID.generate()

      entry =
        Map.merge(scope, %{
          owner: owner,
          view_monitor: monitor_view(scope[:view_pid]),
          wire: Map.take(view.wire, [:manifest_revision, :view_handle, :view_revision]),
          controls:
            Map.new(view.controls, fn {_handle, control} -> {control.node_id, control} end),
          forms: view.forms,
          used: MapSet.new(),
          pending: nil,
          confirmation: nil,
          drawer: nil,
          expires_at: now() + @lifetime_ms
        })

      {{:ok, %{instance: id, view: view}}, Map.put(scopes, id, entry)}
    else
      {{:error, :busy}, scopes}
    end
  end

  def reserve(scopes, owner, id, gesture, submission, caller) do
    scopes = prune(scopes)

    with %{owner: ^owner, pending: nil} = entry <- Map.get(scopes, id),
         {:ok, control} <- find_control(entry, gesture),
         false <- MapSet.member?(entry.used, control.control_handle),
         form <- Map.get(entry.forms, control.form_id),
         :ok <- Form.validate_submission(control.submit, form, submission) do
      operation = if control.action == :MUTATE, do: :interact_mutation, else: :interact_read
      token = make_ref()

      reservation = %{
        token: token,
        handle: control.control_handle,
        operation: operation,
        submit: control.submit,
        monitor: Process.monitor(caller),
        read_only?: control.read_only?
      }

      request = struct!(UiInteract, Map.to_list(entry.wire))

      request = %{
        request
        | operator_scope: entry.operator_scope,
          control_handle: control.control_handle,
          submission: submission
      }

      reply_scope = [
        submit: control.submit,
        read_only?: control.read_only?,
        drawer_open?: entry.surface == :drawer,
        binding_ids: if(form, do: MapSet.new(Map.keys(form.bindings)), else: MapSet.new())
      ]

      result = {:ok, token, entry.context, operation, request, reply_scope}
      {result, Map.put(scopes, id, %{entry | pending: reservation})}
    else
      %{owner: ^owner} -> {{:error, :busy}, scopes}
      {:error, _} = error -> {error, scopes}
      _ -> {{:error, :stale}, scopes}
    end
  end

  def complete(scopes, owner, id, token, result, catalog) do
    scopes = prune(scopes)

    case Map.get(scopes, id) do
      %{owner: ^owner, pending: %{token: ^token} = pending} = entry ->
        release(entry)
        entry = %{entry | pending: nil, used: used_handles(entry.used, pending, result)}
        project(Map.put(scopes, id, entry), id, entry, pending, result, catalog)

      _ ->
        {discard_effect(result), scopes}
    end
  end

  def close(scopes, owner, id) do
    case Map.get(scopes, id) do
      %{owner: ^owner} = entry ->
        release_view(entry)
        Map.delete(scopes, id)

      _ ->
        scopes
    end
  end

  def revoke(scopes, owner) do
    drop(scopes, &(&1.owner == owner))
  end

  def clear(scopes), do: drop(scopes, fn _entry -> true end)

  def caller_down(scopes, monitor) do
    drop(scopes, fn entry ->
      entry.view_monitor == monitor or match?(%{pending: %{monitor: ^monitor}}, entry)
    end)
  end

  def take_drawer(scopes, owner, id, token) do
    scopes = prune(scopes)

    case Map.get(scopes, id) do
      %{owner: ^owner, drawer: {^token, target, mode}} = entry ->
        result = {:ok, target, mode, entry.operator_scope, entry.context}
        {result, Map.put(scopes, id, %{entry | drawer: nil})}

      _ ->
        {{:error, :stale}, scopes}
    end
  end

  def cancel_confirmation(scopes, owner, id, token) do
    case Map.get(scopes, id) do
      %{owner: ^owner, confirmation: {^token, _handle}} = entry ->
        Map.put(scopes, id, %{entry | confirmation: nil})

      _ ->
        scopes
    end
  end

  defp find_control(entry, {:node, id}) do
    case Map.fetch(entry.controls, id) do
      {:ok, %{read_only?: true, control: %{action: :MUTATE}}} ->
        {:error, :denied}

      {:ok, %{control: control} = record} ->
        {:ok, Map.merge(record, Map.from_struct(control))}

      :error ->
        {:error, :stale}
    end
  end

  defp find_control(%{confirmation: {id, handle}}, {:confirm, id}) do
    {:ok,
     %{
       control_handle: handle,
       action: :MUTATE,
       submit: :NO_SUBMISSION,
       form_id: nil,
       read_only?: false
     }}
  end

  defp find_control(_entry, _gesture), do: {:error, :stale}

  defp used_handles(used, %{operation: :interact_mutation, handle: handle}, result) do
    case result do
      {:error, known_unsent}
      when known_unsent in [:busy, :too_large, :stale, :unavailable, :timeout] ->
        used

      _ ->
        MapSet.put(used, handle)
    end
  end

  defp used_handles(used, _pending, _result), do: used

  defp project(
         scopes,
         id,
         entry,
         pending,
         {:ok, %Reply{effect: {:replacement, replacement}} = reply},
         catalog
       ) do
    options =
      case pending do
        %{operation: :interact_mutation, submit: submit} ->
          [receipt: reply.receipt, submit: submit] ++ entry.view_options

        _read ->
          entry.view_options
      end

    case View.validate(replacement, catalog, entry.provider, entry.mode, options) do
      {:ok, view} ->
        scope =
          Map.take(entry, [
            :context,
            :provider,
            :mode,
            :surface,
            :operator_scope,
            :view_options,
            :view_pid
          ])

        case open(Map.delete(scopes, id), entry.owner, scope, view) do
          {{:ok, installed}, scopes} ->
            release_view(entry)
            {{:ok, %{reply | effect: {:replacement, installed}}}, scopes}

          {error, scopes} ->
            {error, scopes}
        end

      {:error, _} ->
        {discard_effect({:ok, reply}), scopes}
    end
  end

  defp project(
         scopes,
         id,
         entry,
         _pending,
         {:ok, %Reply{effect: {:confirmation, confirmation}} = reply},
         _catalog
       ) do
    handle = confirmation.accept_handle

    if MapSet.member?(entry.used, handle) or
         Enum.any?(entry.controls, fn {_id, control} ->
           control.control.control_handle == handle
         end) do
      {discard_effect({:ok, reply}), scopes}
    else
      token = Ecto.UUID.generate()
      entry = %{entry | confirmation: {token, handle}}
      effect = {:confirmation, %{confirmation | accept_handle: token}}
      {{:ok, %{reply | effect: effect}}, Map.put(scopes, id, entry)}
    end
  end

  defp project(
         scopes,
         id,
         entry,
         _pending,
         {:ok, %Reply{effect: {:close_drawer, true}}} = result,
         _catalog
       ) do
    release_view(entry)
    {result, Map.delete(scopes, id)}
  end

  defp project(
         scopes,
         id,
         entry,
         _pending,
         {:ok, %Reply{effect: {:error_code, code}}} = result,
         _catalog
       )
       when code in [:ERROR_CODE_DENIED, :ERROR_CODE_STALE] do
    release_view(entry)
    {result, Map.delete(scopes, id)}
  end

  defp project(
         scopes,
         _id,
         entry,
         _pending,
         {:ok, %Reply{effect: {:navigate, target}}} = result,
         catalog
       ) do
    case Catalog.resolve(catalog, entry.provider, target) do
      {:ok, _declaration} -> {result, scopes}
      {:error, _} -> {discard_effect(result), scopes}
    end
  end

  defp project(
         scopes,
         id,
         entry,
         pending,
         {:ok, %Reply{effect: {:drawer_open, target}} = reply} = result,
         catalog
       ) do
    with {:ok, %{slot: %{key: slot}}} <- Catalog.resolve(catalog, entry.provider, target),
         true <- slot in Keyword.get(catalog.placement, :drawer_slots, []) do
      token = Ecto.UUID.generate()
      mode = if entry.mode == :read_only or pending.read_only?, do: :read_only, else: :editable
      entry = %{entry | drawer: {token, target, mode}}
      effect = {:drawer_open, %{parent: id, grant: token}}
      {{:ok, %{reply | effect: effect}}, Map.put(scopes, id, entry)}
    else
      _ -> {discard_effect(result), scopes}
    end
  end

  defp project(scopes, _id, _entry, _pending, result, _catalog), do: {result, scopes}

  def discard_effect({:ok, %Reply{receipt: receipt}}) when not is_nil(receipt),
    do: {:ok, %Reply{receipt: receipt}}

  def discard_effect({:ok, %Reply{}}), do: {:error, :stale}
  def discard_effect({:error, _} = result), do: result

  defp prune(scopes) do
    time = now()
    drop(scopes, &(&1.expires_at <= time))
  end

  defp drop(scopes, remove?) do
    Map.reject(scopes, fn {_id, entry} ->
      if remove?.(entry) do
        release_view(entry)
        true
      else
        false
      end
    end)
  end

  defp release(%{pending: %{monitor: monitor}}), do: Process.demonitor(monitor, [:flush])
  defp release(_entry), do: :ok

  defp release_view(entry) do
    release(entry)
    if entry.view_monitor, do: Process.demonitor(entry.view_monitor, [:flush])
  end

  defp monitor_view(pid) when is_pid(pid), do: Process.monitor(pid)
  defp monitor_view(_pid), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
