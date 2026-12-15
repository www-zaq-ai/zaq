defmodule Zaq.Ingestion.DocumentWatch do
  @moduledoc """
  Sets direct watch state for signed file and folder Records. Ingestion owns
  document status; Channels owns provider calls and Engine owns the webhook.
  """

  alias Zaq.Accounts.BOActor
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Events, as: ChannelEvents
  alias Zaq.Channels.WebhookUrl
  alias Zaq.Contracts.DocumentSelection
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Identity.ActorNormalizer
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Document, ExternalSource}
  alias Zaq.NodeRouter
  alias Zaq.Repo

  @doc "Sets the desired watch state and reports document outcomes and provider teardown errors."
  def set(request, context) do
    case Zoi.parse(DocumentSelection.watch_schema(), request) do
      {:ok, params} -> set(DocumentSelection.records(params), params.watching, context)
      {:error, _errors} -> {:error, :invalid_watch_input}
    end
  end

  @doc false
  def set(records, watching, context) do
    with {:ok, user} <- BOActor.current_user(context[:actor]) do
      context = watch_context(user, context)

      {targets, skipped} =
        Enum.split_with(Enum.map(records, &resolve_target(&1, context)), &match?({:ok, _}, &1))

      {outcomes, teardown_errors} =
        targets
        |> Enum.map(fn {:ok, target} -> target end)
        |> Enum.group_by(& &1.connector)
        |> Enum.flat_map_reduce([], fn {connector, targets}, errors ->
          {outcomes, teardown_error} = update_connector(connector, targets, watching, context)
          {outcomes, List.wrap(teardown_error) ++ errors}
        end)

      results = skipped ++ outcomes

      {:ok,
       %{
         updated: Enum.count(results, &(&1.status in ["watched", "unwatched"])),
         skipped: Enum.count(results, &(&1.status == "skipped")) + length(teardown_errors),
         results: results,
         teardown_errors: teardown_errors
       }}
    end
  end

  defp watch_context(user, context) do
    bridge =
      Zaq.Config.get(:zaq, :ingestion_data_source_bridge_module, DataSourceBridge,
        config: context[:config]
      )

    %{
      actor: %{user_id: user.id, person_id: ActorNormalizer.person_id(context[:actor])},
      skip_permissions: user.role.name == "super_admin",
      event_opts: [data_source_bridge_module: bridge]
    }
  end

  defp resolve_target(%Record{kind: kind} = record, context) when kind in [:file, :folder] do
    with {:ok, claims} <- Provenance.verify(record),
         %{"provider" => provider, "config_id" => config, "provider_record_id" => id} <- claims,
         true <- is_binary(provider) and provider not in ["", "local"],
         {:ok, config_id} <- connector_id(config),
         true <- is_binary(id) and id != "",
         scope = "data_source/#{provider}/#{config_id}",
         source = "#{scope}/#{id}",
         {:ok, parents} <- authorized_parents(source, kind, claims, context) do
      {:ok,
       %{
         source: source,
         id: id,
         kind: kind,
         parents: parents,
         connector: {provider, config_id, scope}
       }}
    else
      {:error, reason} -> skip(record, reason)
      _ -> skip(record, :invalid_source_record)
    end
  end

  defp resolve_target(record, _context), do: skip(record, :invalid_source_record)

  defp connector_id(config_id) when is_integer(config_id) and config_id > 0, do: {:ok, config_id}

  defp connector_id(config_id) when is_binary(config_id) do
    case Integer.parse(config_id) do
      {id, ""} when id > 0 -> {:ok, id}
      _ -> :error
    end
  end

  defp connector_id(_config_id), do: :error

  defp authorized_parents(_source, _kind, claims, %{skip_permissions: true}),
    do: {:ok, claims["parent_ids"]}

  defp authorized_parents(source, kind, _claims, context) do
    with {:ok, fresh} <- ExternalSource.fetch_record(source, context, kind) do
      {:ok, fresh.parent_ids}
    end
  end

  defp update_connector({provider, config_id, scope} = connector, targets, watching, context) do
    {:ok, result} =
      Repo.transaction(fn ->
        # A connector has one provider webhook, shared by every directly watched document.
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["watch:" <> scope])

        supported? = watch_supported?(provider, config_id, context)

        if watching do
          {request_watches(targets, supported?, context), nil}
        else
          clear_watches(targets, connector, supported?, context)
        end
      end)

    result
  end

  defp request_watches(targets, false, _context),
    do: Enum.map(targets, &skip(&1, :unsupported))

  defp request_watches([%{connector: {provider, config_id, _}} | _] = targets, true, context) do
    watcher_ready? =
      Ingestion.count_watched_provider_documents(provider, config_id, ["watched"]) > 0

    {results, _} =
      Enum.map_reduce(targets, watcher_ready?, fn target, ready? ->
        result = change(target, true, ready?, context)
        {result, ready? or result.status == "watched"}
      end)

    results
  end

  defp clear_watches(targets, {provider, config_id, scope}, supported?, context) do
    results = Enum.map(targets, &change(&1, false, false, context))

    teardown_error =
      if supported? and Enum.any?(results, &(&1.status in ["unwatched", "unchanged"])) and
           Ingestion.count_watched_provider_documents(provider, config_id) == 0 do
        params = %{"config_id" => config_id, "target_source" => scope}

        case ChannelEvents.build_and_dispatch_data_source_unwatch_item_event(
               provider,
               params,
               event_opts(context)
             ).response do
          :ok -> nil
          {:ok, _} -> nil
          {:error, :watch_channel_not_found} -> nil
          {:error, reason} -> %{source: scope, reason: inspect(reason)}
          other -> %{source: scope, reason: inspect(other)}
        end
      end

    {results, teardown_error}
  end

  defp change(%{connector: {provider, config_id, _}} = target, watching, ready?, context) do
    document = Document.get_by_source(target.source)

    inherited =
      Ingestion.data_source_inherited_watch_for_parents(provider, config_id, target.parents)

    state = Ingestion.data_source_record_watch_state(document, inherited)

    cond do
      state.watch_inherited? -> skip(target, :watch_inherited)
      watching -> request(target, document, ready?, context)
      state.watch_status in ["pending", "watched", "error"] -> clear(target)
      document -> outcome(target, "unchanged")
      true -> skip(target, :not_found)
    end
  end

  defp request(target, %Document{watch_status: "watched"}, _ready?, _context),
    do: outcome(target, "unchanged")

  defp request(%{kind: :file} = target, document, _ready?, _context)
       when is_nil(document) or is_nil(document.content),
       do: skip(target, :not_ingested)

  defp request(target, _document, ready?, context) do
    with %{updated: 1} <- Ingestion.request_watch([target]),
         {:ok, metadata} <- ensure_watcher(target, ready?, context),
         {:ok, _document} <- Ingestion.mark_watch_active(target, metadata) do
      outcome(target, "watched")
    else
      {:error, reason} ->
        Ingestion.mark_watch_error(target, reason)
        skip(target, :provider_watch_failed)

      _ ->
        skip(target, :watch_update_failed)
    end
  end

  defp clear(target) do
    case Ingestion.clear_watch([target]) do
      %{updated: 1} -> outcome(target, "unwatched")
      _ -> skip(target, :watch_update_failed)
    end
  end

  defp ensure_watcher(_target, true, _context), do: {:ok, %{status: "watched"}}

  defp ensure_watcher(%{connector: {provider, config_id, _}} = target, false, context) do
    params = %{
      "config_id" => config_id,
      "file_id" => target.id,
      "kind" => to_string(target.kind),
      "target_source" => target.source,
      "webhook_url" => WebhookUrl.build(:data_source, provider, config_id)
    }

    case ChannelEvents.build_and_dispatch_data_source_watch_item_event(
           provider,
           params,
           event_opts(context)
         ).response do
      {:ok, _} = result -> result
      {:error, _} = error -> error
      other -> {:error, other}
    end
  end

  defp watch_supported?(provider, config_id, context) do
    opts = [
      action: :channel_capability_snapshot,
      bridge_module: context.event_opts[:data_source_bridge_module]
    ]

    event =
      Event.new(%{"config_id" => config_id, provider: provider}, :channels, opts: opts)

    with url when is_binary(url) <- WebhookUrl.build(:data_source, provider, config_id),
         response <- NodeRouter.dispatch(event).response,
         %{resolved: resolved} when is_map(resolved) <- unwrap(response) do
      capability =
        Map.get(resolved, :watch_changes_webhook) || Map.get(resolved, "watch_changes_webhook")

      capability not in [nil, false]
    else
      _ -> false
    end
  end

  defp unwrap({:ok, result}), do: result
  defp unwrap(result), do: result

  defp event_opts(context), do: [actor: context.actor, event_opts: context.event_opts]

  defp outcome(%{source: source, id: id}, status), do: %{id: id, source: source, status: status}
  defp outcome(%Record{id: id}, status), do: %{id: to_string(id), status: status}

  defp skip(target, reason) when is_atom(reason),
    do: Map.put(outcome(target, "skipped"), :reason, Atom.to_string(reason))

  defp skip(target, _reason), do: skip(target, :source_access_failed)
end
