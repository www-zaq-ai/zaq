defmodule Zaq.Engine.Extension.UI.Scopes do
  @moduledoc false

  alias Zaq.Engine.Extension.ProviderFailure
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiInteract
  alias Zaq.Engine.Extension.UI.{ActionBindings, Catalog, Form, Reply, View}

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
          action_bindings: view.action_bindings,
          table_cursors: %{},
          used: MapSet.new(),
          pending: nil,
          confirmation: nil,
          drawer: nil,
          expires_at: now() + @lifetime_ms
        })

      {{:ok, %{instance: id, runtime: self(), view: public_view(view)}},
       Map.put(scopes, id, entry)}
    else
      {{:error, :busy}, scopes}
    end
  end

  def reserve(scopes, owner, id, gesture, submission, caller) do
    scopes = prune(scopes)

    with %{owner: ^owner, pending: nil} = entry <- Map.get(scopes, id),
         {:ok, control} <- find_control(entry, gesture),
         false <- MapSet.member?(entry.used, control.control_handle) do
      reserve_control(scopes, id, entry, control, submission, caller)
    else
      %{owner: ^owner} -> {{:error, :busy}, scopes}
      {:error, _} = error -> {error, scopes}
      _ -> {{:error, :stale}, scopes}
    end
  end

  defp reserve_control(scopes, id, entry, control, submission, caller) do
    form = Map.get(entry.forms, control.form_id)
    trigger = get_in(entry, [:action_bindings, :triggers, Map.get(control, :node_id)])

    case Form.validate_submission(control.submit, form, submission) do
      :ok when is_nil(trigger) ->
        reserve_interaction(scopes, id, entry, control, form, submission, caller)

      :ok ->
        reserve_trigger(scopes, id, entry, control, trigger, submission, caller)

      {:error, _} = error ->
        {submission_error(error, control, trigger), scopes}
    end
  end

  # This signal is only emitted before reserving or consuming the bound submit handle.
  defp submission_error(
         {:error, reason},
         %{submit: :FORM_VALUES},
         %{target: %{access: :mutating}}
       )
       when reason in [:invalid_value, :missing_required_binding, :invalid_argument],
       do: {:error, {:invalid_submission, reason}}

  defp submission_error(error, _control, _trigger), do: error

  defp reserve_interaction(scopes, id, entry, control, form, submission, caller) do
    operation = if control.action == :MUTATE, do: :interact_mutation, else: :interact_read
    token = make_ref()

    reservation = %{
      token: token,
      handle: control.control_handle,
      node_id: Map.get(control, :node_id),
      form_id: control.form_id,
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
  end

  defp reserve_trigger(scopes, id, entry, control, trigger, submission, caller) do
    case ActionBindings.arguments(trigger, submission) do
      {:ok, args} ->
        write? = trigger.target.access == :mutating
        used = if write?, do: MapSet.put(entry.used, control.control_handle), else: entry.used

        pending = %{
          operation: :provider_trigger,
          node_id: control.node_id,
          form_id: control.form_id,
          submit: control.submit,
          target: trigger.target,
          args: args,
          refresh: trigger.refresh,
          write?: write?
        }

        reserve_provider(scopes, id, %{entry | used: used}, pending, caller)

      {:error, _} = error ->
        {submission_error(error, control, trigger), scopes}
    end
  end

  def reserve_table(scopes, owner, id, table_id, page, caller) do
    scopes = prune(scopes)

    with %{owner: ^owner, pending: nil} = entry <- Map.get(scopes, id),
         {:ok, table} <- Map.fetch(get_in(entry, [:action_bindings, :tables]) || %{}, table_id),
         {:ok, token} <- table_cursor(entry, table_id, page),
         {:ok, args} <- ActionBindings.page_arguments(table, token) do
      pending = %{
        operation: :provider_table,
        target: table.target,
        args: args,
        table: table,
        table_id: table_id,
        page_token: token
      }

      reserve_provider(scopes, id, entry, pending, caller)
    else
      %{owner: ^owner} -> {{:error, :busy}, scopes}
      {:error, _} = error -> {error, scopes}
      _ -> {{:error, :stale}, scopes}
    end
  end

  defp reserve_provider(scopes, id, entry, pending, caller) do
    token = make_ref()
    pending = Map.merge(pending, %{token: token, monitor: Process.monitor(caller)})
    {{:ok, :provider, token}, Map.put(scopes, id, %{entry | pending: pending})}
  end

  def provider_request(scopes, owner, id, token, context) do
    time = now()

    case Map.get(scopes, id) do
      %{
        owner: ^owner,
        context: ^context,
        expires_at: expires,
        pending: %{token: ^token, target: target, args: args}
      }
      when expires > time ->
        {:ok, target, args}

      _ ->
        {:error, :stale}
    end
  end

  def claim_provider(scopes, id, token) do
    case Map.get(scopes, id) do
      %{pending: %{token: ^token, target: _} = pending} = entry ->
        if pending[:claimed?],
          do: {:error, :stale},
          else: {:ok, Map.put(scopes, id, %{entry | pending: Map.put(pending, :claimed?, true)})}

      _ ->
        {:error, :stale}
    end
  end

  def complete_provider(scopes, owner, id, token, result) do
    scopes = prune(scopes)

    case Map.get(scopes, id) do
      %{owner: ^owner, pending: %{token: ^token, target: _} = pending} = entry ->
        case provider_validation(entry, pending, result) do
          {:ok, reply} ->
            {{:recover, reply}, scopes}

          :error ->
            release(entry)
            {reply, entry} = provider_result(%{entry | pending: nil}, pending, result)
            {reply, Map.put(scopes, id, entry)}
        end

      _ ->
        {{:error, :stale}, scopes}
    end
  end

  defp provider_validation(
         entry,
         %{
           operation: :provider_trigger,
           claimed?: true,
           write?: true,
           submit: :FORM_VALUES,
           node_id: node
         },
         {:error,
          %ProviderFailure{
            code: :INVALID_ARGUMENT,
            effects_may_have_occurred: false,
            argument_issues: [_ | _] = issues
          }}
       ) do
    trigger = entry.action_bindings.triggers[node]

    with {:ok, fields} <- ActionBindings.field_outcomes(trigger, issues) do
      {:ok,
       %Reply{
         receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED, items: []},
         effect: {:validation_present, true},
         fields: fields
       }}
    end
  end

  defp provider_validation(_entry, _pending, _result), do: :error

  defp provider_result(entry, %{operation: :provider_trigger} = pending, {:ok, _}) do
    status = if pending.write?, do: :applied, else: :read
    {{:ok, %{binding_effect: status, refresh: pending.refresh}}, entry}
  end

  defp provider_result(entry, %{operation: :provider_table} = pending, {:ok, result}) do
    with {:ok, %{rows: rows, next_page_token: cursor}} <-
           ActionBindings.page(pending.table, result),
         true <- is_nil(cursor) or cursor != pending.page_token do
      entry = put_in(entry.table_cursors[pending.table_id], cursor)

      {{:ok,
        %{
          binding_effect: :table,
          table_id: pending.table_id,
          rows: rows,
          has_next?: not is_nil(cursor)
        }}, entry}
    else
      _ -> {{:error, :invalid_result}, entry}
    end
  end

  defp provider_result(entry, pending, {:error, %ProviderFailure{} = detail}),
    do: provider_result(entry, pending, {:error, ProviderFailure.reason(detail)})

  defp provider_result(entry, %{write?: true}, {:error, :outcome_unknown}),
    do: {{:error, :outcome_unknown}, entry}

  defp provider_result(entry, _pending, {:error, _}),
    do: {{:error, :unavailable}, entry}

  defp table_cursor(_entry, _table, :first), do: {:ok, nil}

  defp table_cursor(entry, table, :next) do
    case Map.get(entry.table_cursors, table) do
      token when is_binary(token) -> {:ok, token}
      _ -> {:error, :stale}
    end
  end

  defp table_cursor(_entry, _table, _page), do: {:error, :invalid_argument}

  defp public_view(%View{action_bindings: nil} = view), do: view

  defp public_view(%View{action_bindings: bindings} = view) do
    triggers =
      Map.new(bindings.triggers, fn {id, trigger} -> {id, trigger.target.access == :mutating} end)

    forms =
      for {_handle, control} <- view.controls,
          is_integer(control.form_id),
          Map.has_key?(triggers, control.node_id),
          do: control.form_id

    %{
      view
      | wire: %{view.wire | action_bindings: nil},
        action_bindings: %{triggers: triggers, tables: Map.keys(bindings.tables), forms: forms}
    }
  end

  def invalidate_bindings(scopes), do: drop(scopes, &(&1.action_bindings != nil))

  def recovery_render(scopes, owner, id, token) do
    scopes = prune(scopes)

    case scopes[id] do
      %{owner: ^owner, context: context, render: render, pending: %{token: ^token}} ->
        {{:ok, context, render}, scopes}

      _ ->
        {{:error, :stale}, scopes}
    end
  end

  def complete(scopes, owner, id, token, result, catalog, snapshot) do
    scopes = prune(scopes)

    case Map.get(scopes, id) do
      %{owner: ^owner, pending: %{token: ^token} = pending} = entry ->
        release(entry)
        entry = %{entry | pending: nil, used: used_handles(entry.used, pending, result)}
        pending = Map.put(pending, :provider_snapshot, snapshot)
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

    options =
      if entry.action_bindings,
        do: Keyword.put(options, :provider_snapshot, pending.provider_snapshot),
        else: options

    with {:ok, view} <- View.validate(replacement, catalog, entry.provider, entry.mode, options),
         true <- compatible_recovery?(reply, entry, pending, view) do
      scope =
        Map.take(entry, [
          :context,
          :render,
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
          {installed, scopes} = retain_tables(pending, entry, installed, scopes)
          {{:ok, %{reply | effect: {:replacement, installed}}}, scopes}

        {error, scopes} ->
          {error, scopes}
      end
    else
      _ ->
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

  defp retain_tables(%{operation: :provider_trigger}, entry, installed, scopes) do
    scopes = put_in(scopes[installed.instance].table_cursors, entry.table_cursors)
    {Map.put(installed, :retain_tables?, true), scopes}
  end

  defp retain_tables(_pending, _entry, installed, scopes), do: {installed, scopes}

  defp compatible_recovery?(
         %Reply{receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED}},
         entry,
         %{node_id: node, form_id: form_id, submit: submit},
         view
       )
       when is_integer(form_id) do
    fresh? = Enum.all?(entry.used, &(not Map.has_key?(view.controls, &1)))

    fresh? and entry.wire.view_handle != view.wire.view_handle and
      get_in(entry.action_bindings, [:tables]) == get_in(view.action_bindings, [:tables]) and
      get_in(entry.action_bindings, [:triggers, node]) ==
        get_in(view.action_bindings, [:triggers, node]) and
      Enum.any?(view.controls, fn
        {_, %{node_id: ^node, form_id: ^form_id, control: %{action: :MUTATE, submit: ^submit}}} ->
          true

        _ ->
          false
      end) and same_bindings?(entry.forms[form_id], view.forms[form_id])
  end

  defp compatible_recovery?(_reply, _entry, _pending, _view), do: true

  defp same_bindings?(%Form{bindings: old}, %Form{bindings: new})
       when map_size(old) == map_size(new) do
    Enum.all?(old, fn {id, binding} ->
      case new[id] do
        nil ->
          false

        next ->
          binding.protected? == next.protected? and
            %{binding.wire | initial: nil} == %{next.wire | initial: nil}
      end
    end)
  end

  defp same_bindings?(_, _), do: false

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
