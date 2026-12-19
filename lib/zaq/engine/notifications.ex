defmodule Zaq.Engine.Notifications do
  @moduledoc """
  Notification center for ZAQ.

  The single exit point for all outbound communication from ZAQ to any user or
  person, across any channel. Other modules fire-and-forget. The notification
  center handles routing, filtering, fallback delivery, and logging.

  ## Usage

      {:ok, notification} = Notification.build(%{
        recipient_channels: [%{platform: "email", identifier: "u@example.com"}],
        sender: "system",
        subject: "Hello",
        body: "World"
      })
      Notifications.notify(notification)
      # => {:ok, %{status: :sent, channel: "email", channel_identifier: "u@example.com"}}

  ## Threading

  The notification center never interprets channel wire formats. Per attempt it
  resolves the prior-thread anchor (an opaque map) and passes it down on
  `Outgoing.thread_anchor`; the provider bridge interprets it, threads the send,
  and returns a delivery receipt whose `anchor` is persisted verbatim on the log.

  SMTP configuration and email threading mechanics live in
  `Zaq.Channels.EmailBridge` (see `docs/services/channels.md`).
  """

  require Logger

  import Ecto.Query

  alias Zaq.Accounts
  alias Zaq.Accounts.BOActor
  alias Zaq.Accounts.People
  alias Zaq.Channels.Events, as: ChannelEvents
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Conversations
  alias Zaq.Engine.Messages.Outgoing
  alias Zaq.Engine.Notifications.AdminReport
  alias Zaq.Engine.Notifications.Notification
  alias Zaq.Engine.Notifications.NotificationLog
  alias Zaq.Engine.Resources.Query, as: ResourcesQuery
  alias Zaq.Engine.Resources.Registry, as: ResourcesRegistry
  alias Zaq.Event
  alias Zaq.Repo

  @type notification_result :: %{
          required(:status) => :sent | :skipped | :failed,
          required(:notification_log_id) => integer() | nil,
          optional(:channel) => String.t() | nil,
          optional(:channel_identifier) => String.t() | nil,
          optional(:reason) => term(),
          # Threading pointers, surfaced on `:sent` only (never on skipped/failed,
          # so a message the recipient never received can't become a phantom parent).
          optional(:message_id) => String.t(),
          optional(:thread_id) => String.t(),
          optional(:thread_metadata) => map()
        }

  @doc """
  Lists shared notification audit-log summaries for a current authenticated BO actor.

  Supports page/per_page and recipient_filter with atom or string keys. Pages have
  1–100 rows, offsets at most 1,000,000, and valid UTF8 filters at most 256 graphemes
  and 1024 bytes. Recipient filtering retains its case-insensitive SQL wildcards.
  Admin recipients do not restrict the existing shared BO browsing audience.
  """
  @spec list_logs(term(), term()) :: {:ok, map()} | {:error, term()}
  def list_logs(params, actor) do
    with {:ok, _user} <- BOActor.current_user(actor),
         {:ok, {page, per_page, filter}} <- log_page_params(params) do
      {:ok, NotificationLog.list_page(page, per_page, filter)}
    end
  end

  @doc "Reads full saved log detail for a current BO actor; invalid or missing IDs return not_found."
  @spec get_log(term(), term()) :: {:ok, NotificationLog.t()} | {:error, term()}
  def get_log(id, actor) do
    with {:ok, _user} <- BOActor.current_user(actor),
         {:ok, id} <- log_id(id) do
      case NotificationLog.get(id) do
        nil -> {:error, :not_found}
        log -> {:ok, log}
      end
    end
  end

  defp log_page_params(params) when is_map(params) do
    page = get_attr(params, :page, 1)
    per_page = get_attr(params, :per_page, 20)
    filter = get_attr(params, :recipient_filter, "")

    if valid_log_page?(page, per_page) and valid_log_filter?(filter),
      do: {:ok, {page, per_page, String.trim(filter)}},
      else: {:error, :invalid_notification_log_query}
  end

  defp log_page_params(_params), do: {:error, :invalid_notification_log_query}

  defp valid_log_page?(page, per_page) do
    is_integer(page) and page >= 1 and is_integer(per_page) and per_page in 1..100 and
      (page - 1) * per_page <= 1_000_000
  end

  defp valid_log_filter?(filter) do
    is_binary(filter) and byte_size(filter) <= 1024 and String.valid?(filter) and
      String.length(filter) <= 256
  end

  defp log_id(id) when is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807,
    do: {:ok, id}

  defp log_id(id) when is_binary(id) and byte_size(id) <= 20 do
    case Integer.parse(id) do
      {parsed, ""} -> log_id(parsed)
      _ -> {:error, :not_found}
    end
  end

  defp log_id(_id), do: {:error, :not_found}

  @doc """
  Returns true if a bridge is configured for the given platform string.
  """
  @spec bridge_available?(String.t(), keyword()) :: boolean()
  def bridge_available?(platform, opts \\ []) when is_binary(platform) do
    event =
      Event.new(%{platform: platform}, :channels,
        opts: [action: :bridge_available] |> maybe_put_config(opts)
      )

    node_router_module(opts).dispatch(event)
    |> Map.get(:response, false)
    |> Kernel.==(true)
  end

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc """
  Builds and dispatches a notification for a person.

  The person's configured channels define preferred/fallback delivery order via
  `PersonChannel.weight`; unavailable channels are filtered by `notify/1`.
  """
  @spec notify_person(term(), map(), keyword()) ::
          {:ok, notification_result()} | {:error, term()}
  def notify_person(person_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, person} <- fetch_person(person_id, opts),
         {:ok, notification} <- build_person_notification(person, attrs) do
      notify(notification, opts)
    end
  end

  @doc """
  Builds and dispatches a notification for one BO user through the notification center.

  The user's canonical account email is the delivery identifier. Callers supply a
  user id, not an email address, so actions cannot become arbitrary-email relays.
  """
  @spec notify_user(term(), map(), keyword()) ::
          {:ok, notification_result()} | {:error, term()}
  def notify_user(user_id, attrs, opts \\ []) when is_map(attrs) do
    accounts_module = Keyword.get(opts, :accounts_module, Accounts)

    case accounts_module.get_user(user_id) do
      nil ->
        {:error, "user_not_found:#{user_id}"}

      user ->
        with {:ok, notification} <- build_user_notification(user, attrs) do
          notify(notification, opts)
        end
    end
  end

  @doc """
  Notifies a deduplicated list of BO users and returns an aggregate summary.

  Every unique authorized recipient is attempted. Delivery failures are captured
  per user in the successful summary so one bad recipient does not prevent the
  rest of the batch from receiving the message.
  """
  @spec notify_users([term()], map(), keyword()) :: {:ok, map()} | {:error, term()}
  def notify_users(user_ids, attrs, opts \\ []) when is_list(user_ids) and is_map(attrs) do
    unique_user_ids = Enum.uniq(user_ids)

    with :ok <- valid_user_ids(unique_user_ids),
         :ok <- authorize_user_ids(unique_user_ids, opts) do
      results =
        Enum.map(unique_user_ids, fn user_id ->
          user_id
          |> notify_user(attrs, opts)
          |> user_result(user_id)
        end)

      {:ok,
       %{
         requested_count: length(user_ids),
         recipient_count: length(unique_user_ids),
         sent_count: count_status(results, :sent),
         skipped_count: count_status(results, :skipped),
         failed_count: count_status(results, :failed),
         results: results
       }}
    end
  end

  @doc """
  Records immutable maintenance-report text and publication intent.

  Requires explicit trusted `skip_permissions: true` options, never request or
  actor fields. May participate in the producer's local maintenance transaction;
  no delivery occurs here. Exact key/payload retries return the same report.
  """
  @spec record_admin_report(String.t(), map(), keyword()) ::
          {:ok, AdminReport.t()} | {:error, term()}
  def record_admin_report(key, attrs, opts \\ []) when is_map(attrs) do
    if Keyword.get(opts, :skip_permissions) == true do
      with {:ok, _} <- Notification.build(Map.take(attrs, [:subject, :body])) do
        AdminReport.record(key, attrs)
      end
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Publishes a committed report to current BO admins, then optionally delivers it.

  Requires explicit trusted `skip_permissions: true`. The report and unique user
  logs commit before Channels is consulted. `deliver: false` persists BO-only
  receipts for later delivery. Retrying resumes pending logs, not grant cleanup.
  External delivery is at-least-once across a crash; BO logs are never duplicated.
  """
  @spec publish_admin_report(pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def publish_admin_report(report_id, opts \\ []) do
    cond do
      Keyword.get(opts, :skip_permissions) != true -> {:error, :unauthorized}
      Repo.in_transaction?() -> {:error, :report_not_committed}
      not (is_integer(report_id) and report_id > 0) -> {:error, :invalid_report_id}
      true -> publish_report(report_id, opts)
    end
  end

  defp publish_report(report_id, opts) do
    with {:ok, logs} <- persist_admin_report_logs(report_id) do
      results = Enum.map(logs, &report_delivery_result(&1, opts))

      {:ok,
       %{
         status: :published,
         report_id: report_id,
         notification_log_ids: Enum.map(logs, & &1.id),
         results: results
       }}
    end
  end

  defp report_delivery_result(log, opts) do
    if Keyword.get(opts, :deliver, true),
      do: deliver_report_log(log, opts),
      else: report_log_result(log)
  end

  defp persist_admin_report_logs(report_id) do
    Repo.transaction(fn ->
      report = Repo.one(from r in AdminReport, where: r.id == ^report_id, lock: "FOR UPDATE")
      if is_nil(report), do: Repo.rollback(:not_found)
      admins = Accounts.list_users() |> Enum.filter(&admin_user?/1) |> Enum.sort_by(& &1.id)
      if admins == [], do: Repo.rollback(:no_admin_recipients)

      Enum.each(admins, &persist_admin_report_log(report, &1))

      case AdminReport.mark_published(report) do
        {:ok, _} ->
          Repo.all(
            from l in NotificationLog, where: l.admin_report_id == ^report.id, order_by: l.id
          )

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp persist_admin_report_log(report, user) do
    with {:ok, notification} <-
           build_user_notification(user, %{subject: report.subject, body: report.body}),
         {:ok, _log} <-
           NotificationLog.create_report_log(report.id, notification_log_attrs(notification)) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp admin_user?(%{role: %{name: "admin"}}), do: true
  defp admin_user?(_user), do: false

  defp deliver_report_log(receipt, opts) do
    result =
      Repo.transaction(fn ->
        from(l in NotificationLog, where: l.id == ^receipt.id, lock: "FOR UPDATE")
        |> Repo.one!()
        |> resume_report_log(opts)
      end)

    case result do
      {:ok, delivery} ->
        delivery

      {:error, reason} ->
        Map.merge(report_log_result(receipt), %{status: :failed, reason: reason})
    end
  end

  defp resume_report_log(%{status: "pending"} = log, opts) do
    user = Accounts.get_user(log.recipient_ref_id)

    if admin_user?(user) do
      {:ok, notification} =
        build_user_notification(user, %{
          subject: log.payload["subject"],
          body: log.payload["body"],
          sender: log.sender
        })

      deliver_saved_report(log, notification, opts)
    else
      {:ok, skipped} = NotificationLog.transition_status(log, "skipped")
      Map.put(report_log_result(skipped), :reason, :recipient_no_longer_admin)
    end
  end

  defp resume_report_log(log, _opts), do: report_log_result(log)

  defp deliver_saved_report(log, notification, opts) do
    {channels, skipped} = configured_notification_channels(notification, opts)
    {_outcome, result} = dispatch_notification(log, channels, skipped, notification, opts)
    Map.put(result, :user_id, log.recipient_ref_id)
  rescue
    _error -> failed_report_delivery(log)
  catch
    :exit, _reason -> failed_report_delivery(log)
  end

  defp failed_report_delivery(log) do
    {:ok, failed} = NotificationLog.transition_status(log, "failed")
    Map.put(report_log_result(failed), :reason, :delivery_unavailable)
  end

  defp report_log_result(log) do
    %{
      notification_log_id: log.id,
      user_id: log.recipient_ref_id,
      status: String.to_existing_atom(log.status)
    }
  end

  @doc """
  Dispatches a validated `%Notification{}` struct.

  - Empty `recipient_channels` → returns a skipped result without creating a log
  - Non-empty channels → creates a log, tries each configured channel inline, and returns the final delivery result

  Only accepts a `%Notification{}` struct — pass a plain map to
  `Notification.build/1` first.
  """
  @spec notify(Notification.t(), keyword()) ::
          {:ok, notification_result()} | {:error, notification_result()}
  def notify(notification, opts \\ [])

  def notify(%Notification{recipient_channels: []} = notification, _opts) do
    message =
      "[Notifications] skipped — no recipient_channels (sender=#{notification.sender}, recipient=#{notification.recipient_name})"

    Logger.info(message)

    {:ok, %{status: :skipped, notification_log_id: nil, reason: :no_recipient_channels}}
  end

  def notify(%Notification{} = notification, opts) do
    {channels, skipped_channels} = configured_notification_channels(notification, opts)
    {:ok, log} = NotificationLog.create_log(notification_log_attrs(notification))
    dispatch_notification(log, channels, skipped_channels, notification, opts)
  end

  defp configured_notification_channels(notification, opts) do
    Enum.reduce(notification.recipient_channels, {[], []}, fn ch, {configured, skipped} ->
      platform = Map.get(ch, :platform)
      identifier = Map.get(ch, :identifier)

      case Enum.any?(
             ChannelConfig.list_person_channel_configs(
               platform,
               Map.get(ch, :channel_config_id)
             ),
             & &1.enabled
           ) and bridge_available?(platform, opts) do
        true ->
          entry = %{
            "platform" => platform,
            "identifier" => identifier,
            "channel_config_id" => Map.get(ch, :channel_config_id)
          }

          {configured ++ [entry], skipped}

        _ ->
          {configured, skipped ++ [ch]}
      end
    end)
  end

  defp notification_log_attrs(notification) do
    {ref_type, ref_id} =
      case notification.recipient_ref do
        {type, id} -> {to_string(type), id}
        nil -> {nil, nil}
      end

    %{
      sender: notification.sender,
      recipient_name: notification.recipient_name,
      recipient_ref_type: ref_type,
      recipient_ref_id: ref_id,
      payload: %{
        "subject" => notification.subject,
        "body" => notification.body,
        "html_body" => notification.html_body
      }
    }
  end

  defp dispatch_notification(log, channels, skipped_channels, notification, opts) do
    Enum.each(skipped_channels, fn channel ->
      NotificationLog.append_attempt(
        log.id,
        Map.get(channel, :platform),
        Map.get(channel, :identifier),
        {:error, "not configured"}
      )
    end)

    if channels == [] do
      NotificationLog.transition_status(log, "skipped")

      message =
        "[Notifications] skipped — no configured channels (sender=#{notification.sender}, log_id=#{log.id})"

      Logger.info(message)

      reason =
        if notification.recipient_channels == [],
          do: :no_recipient_channels,
          else: :no_configured_channels

      {:ok, %{status: :skipped, notification_log_id: log.id, reason: reason}}
    else
      dispatch_inline(
        log,
        channels,
        notification.metadata,
        opts,
        threading_ctx(notification, opts)
      )
    end
  end

  # Everything the email arm needs to resolve an anchor: who we are writing to and
  # the key their conversation is grouped under (`topic` first, then `subject` —
  # the same precedence persistence uses).
  defp threading_ctx(%Notification{} = notification, opts) do
    person_id =
      case notification.recipient_ref do
        {:person, id} -> id
        _ -> nil
      end

    topic = metadata_value(notification.metadata, "topic")
    subject = notification.subject

    %{
      node_router: node_router_module(opts),
      person_id: person_id,
      topic: topic,
      subject: subject,
      # The key the thread is chained under. `topic` first, then `subject` — the
      # same precedence conversation grouping uses. Blank → nil, which skips the
      # anchor entirely rather than risk chaining two unrelated leads together
      # under an empty key (Bug #8).
      thread_key: presence(topic) || presence(subject)
    }
  end

  defp presence(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp presence(_value), do: nil

  defp metadata_value(metadata, key) when is_map(metadata) do
    Map.get(metadata, key) || Map.get(metadata, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp metadata_value(_metadata, _key), do: nil

  defp dispatch_inline(log, [], _metadata, _opts, _ctx) do
    NotificationLog.transition_status(log, "failed")

    Logger.warning("[Notifications] log #{log.id} failed — all channels exhausted")

    {:error, %{status: :failed, notification_log_id: log.id, reason: :all_channels_failed}}
  end

  defp dispatch_inline(log, [channel | rest], metadata, opts, ctx) do
    platform = channel["platform"]
    identifier = channel["identifier"]

    # Resolved per attempt, not once per notification: on fallback the channel
    # that actually delivers must be the one whose anchor we store (Bug #12).
    anchor = resolve_anchor(platform, ctx)

    outgoing = %Outgoing{
      body: Map.get(log.payload, "body", ""),
      channel_id: identifier,
      # The platform string as configured — the channels node resolves its own
      # bridge from it; the engine never maps providers to bridge modules.
      provider: platform,
      routing_context: %{channel_config_id: channel["channel_config_id"]},
      thread_anchor: anchor,
      metadata:
        Map.merge(metadata, %{
          "subject" => Map.get(log.payload, "subject"),
          "html_body" => Map.get(log.payload, "html_body")
        })
    }

    result = deliver_via_channels(outgoing, opts)
    NotificationLog.append_attempt(log.id, platform, identifier, attempt_status(result))

    case result do
      {:ok, receipt} ->
        mark_sent(log, platform, identifier, receipt, ctx)

      {:error, _reason} ->
        # A failed attempt produces no receipt — nothing is surfaced or
        # persisted, so it can't become a phantom parent (Bug #3).
        dispatch_inline(log, rest, metadata, opts, ctx)
    end
  end

  # The chain of messages we have actually sent this person under this key is the
  # source of truth, and it lives on the notification log — written on the sent
  # transition by the same code that saw delivery succeed. The conversation store
  # is consulted second: it carries the anchor for a thread ZAQ did not start (an
  # inbound message the person sent us) and for messages persisted by a workflow
  # before this path existed. The anchor is opaque here — only the provider bridge
  # interprets its contents.
  defp resolve_anchor(platform, %{person_id: person_id} = ctx) do
    NotificationLog.thread_anchor(person_id, ctx.thread_key) ||
      conversation_thread_anchor(person_id, platform, ctx)
  end

  # The grouping key and channel type are computed by the channel node that
  # owns the platform — the same computation persistence stamps on the incoming
  # envelope — so the anchor lookup and the message it anchors resolve the same
  # conversation. Platforms without conversation-inherited threading resolve a
  # nil key and skip the lookup entirely.
  defp conversation_thread_anchor(person_id, platform, ctx) do
    case outbound_conversation_identity(platform, ctx) do
      %{channel_type: channel_type, conversation_key: key}
      when is_binary(channel_type) and is_binary(key) ->
        Conversations.latest_thread_anchor(person_id, channel_type, key)

      _ ->
        nil
    end
  end

  defp outbound_conversation_identity(platform, ctx) do
    event =
      Event.new(%{platform: platform, topic: ctx.topic, subject: ctx.subject}, :channels,
        opts: [action: :conversation_identity]
      )

    case ctx.node_router.dispatch(event) do
      %{response: %{} = identity} -> identity
      _ -> nil
    end
  end

  defp attempt_status({:ok, _receipt}), do: :ok
  defp attempt_status({:error, _reason} = error), do: error

  defp mark_sent(log, platform, identifier, receipt, ctx) do
    base = %{
      status: :sent,
      notification_log_id: log.id,
      channel: platform,
      channel_identifier: identifier
    }

    result =
      case NotificationLog.transition_status(log, "sent") do
        {:ok, _} ->
          # Only now — the message is out. This is what the next send anchors onto,
          # with no downstream step required to carry it there.
          NotificationLog.record_threading(log, ctx.thread_key, receipt_anchor(receipt))

          base

        {:error, reason} ->
          Logger.warning(
            "[Notifications] log #{log.id} sent but status update failed: #{inspect(reason)}"
          )

          Map.put(base, :reason, reason)
      end

    {:ok, put_threading_result(result, receipt)}
  end

  defp receipt_anchor(receipt) do
    case Map.get(receipt, :anchor) || Map.get(receipt, "anchor") do
      anchor when is_map(anchor) -> anchor
      _ -> %{}
    end
  end

  # Threading pointers ride the receipt as the bridge returned them: generic
  # cross-channel pointers as named fields, channel-specific residue inside the
  # opaque `thread_metadata`.
  defp put_threading_result(result, receipt) when map_size(receipt) == 0, do: result

  defp put_threading_result(result, receipt) do
    [:message_id, :thread_id, :thread_metadata]
    |> Enum.reduce(result, fn key, acc ->
      case Map.get(receipt, key) || Map.get(receipt, Atom.to_string(key)) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp deliver_via_channels(%Outgoing{} = outgoing, opts) do
    case ChannelEvents.build_and_dispatch_deliver_outgoing_event(outgoing,
           node_router: node_router_module(opts),
           event_opts: channels_event_opts(opts)
         ) do
      %{response: {:ok, receipt}} when is_map(receipt) -> {:ok, receipt}
      # A channels node still running the pre-receipt contract (rolling deploy).
      %{response: :ok} -> {:ok, %{}}
      %{response: {:error, _reason} = error} -> error
      _other -> {:error, :unexpected_response}
    end
  end

  defp fetch_person(person_id, opts) do
    people_module = Keyword.get(opts, :people_module, People)

    case people_module.get_person_with_channels(person_id) do
      nil -> {:error, "person_not_found:#{person_id}"}
      person -> {:ok, person}
    end
  end

  defp valid_user_ids(user_ids) do
    if Enum.all?(user_ids, &(is_integer(&1) and &1 > 0)) do
      :ok
    else
      {:error, {:invalid_request, :user_ids}}
    end
  end

  defp authorize_user_ids(user_ids, opts) do
    if Keyword.get(opts, :skip_permissions, false) do
      :ok
    else
      authorize_actor_user_ids(user_ids, opts)
    end
  end

  defp authorize_actor_user_ids(user_ids, opts) do
    with {:ok, descriptor} <- ResourcesRegistry.get("user"),
         {:ok, query} <- ResourcesQuery.authorized_query(descriptor, authorization_context(opts)) do
      authorized_ids = authorized_user_ids(query, user_ids)

      if MapSet.subset?(MapSet.new(user_ids), authorized_ids) do
        :ok
      else
        {:error, :unauthorized}
      end
    end
  end

  defp authorization_context(opts) do
    %{
      actor: Keyword.get(opts, :actor),
      skip_permissions: Keyword.get(opts, :skip_permissions, false)
    }
  end

  defp authorized_user_ids(query, user_ids) do
    query
    |> where([user], user.id in ^user_ids)
    |> select([user], user.id)
    |> distinct(true)
    |> Repo.all()
    |> MapSet.new()
  end

  defp build_person_notification(person, attrs) do
    Notification.build(%{
      recipient_name: person.full_name,
      recipient_ref: {:person, person.id},
      recipient_channels: person_channels(person),
      sender: get_attr(attrs, :sender, "system"),
      subject: get_attr(attrs, :subject),
      body: get_attr(attrs, :message) || get_attr(attrs, :body),
      html_body: get_attr(attrs, :html_body),
      metadata: get_attr(attrs, :metadata, %{})
    })
  end

  defp build_user_notification(user, attrs) do
    Notification.build(%{
      recipient_name: user.username,
      recipient_ref: {:user, user.id},
      recipient_channels: user_channels(user),
      sender: get_attr(attrs, :sender, "system"),
      subject: get_attr(attrs, :subject),
      body: get_attr(attrs, :message) || get_attr(attrs, :body),
      html_body: get_attr(attrs, :html_body),
      metadata: get_attr(attrs, :metadata, %{})
    })
  end

  defp user_channels(%{email: email}) when is_binary(email) do
    case String.trim(email) do
      "" -> []
      email -> [%{platform: "email", identifier: email}]
    end
  end

  defp user_channels(_user), do: []

  defp user_result({:ok, %{status: status} = result}, user_id) when status in [:sent, :skipped] do
    %{
      user_id: user_id,
      status: status,
      notification_log_id: Map.get(result, :notification_log_id),
      channel: Map.get(result, :channel),
      channel_identifier: Map.get(result, :channel_identifier),
      reason: Map.get(result, :reason)
    }
  end

  defp user_result({:error, %{status: :failed} = result}, user_id) do
    %{
      user_id: user_id,
      status: :failed,
      notification_log_id: Map.get(result, :notification_log_id),
      channel: Map.get(result, :channel),
      channel_identifier: Map.get(result, :channel_identifier),
      reason: Map.get(result, :reason)
    }
  end

  defp user_result({:error, reason}, user_id) do
    %{
      user_id: user_id,
      status: :failed,
      notification_log_id: nil,
      channel: nil,
      channel_identifier: nil,
      reason: reason
    }
  end

  defp count_status(results, status), do: Enum.count(results, &(&1.status == status))

  defp person_channels(person) do
    person.channels
    |> Enum.sort_by(& &1.weight)
    |> Enum.map(fn channel ->
      %{
        platform: channel.platform,
        channel_config_id: channel.channel_config_id,
        identifier: delivery_identifier(channel)
      }
    end)
  end

  # `channel_identifier` identifies the person on the provider (for example a
  # Mattermost user id). `dm_channel_id`, when present, is the deliverable
  # direct-message channel id and must be preferred for outbound notifications.
  defp delivery_identifier(channel) do
    first_present([channel.dm_channel_id, channel.channel_identifier])
  end

  defp first_present(values) do
    Enum.find(values, fn
      value when is_binary(value) -> String.trim(value) != ""
      value -> not is_nil(value)
    end)
  end

  defp get_attr(attrs, key, default \\ nil),
    do: Map.get(attrs, key, Map.get(attrs, to_string(key), default))

  defp node_router_module(opts) do
    Keyword.get_lazy(opts, :node_router, fn ->
      Application.get_env(:zaq, :notifications_node_router_module, Zaq.NodeRouter)
    end)
  end

  defp maybe_put_config(event_opts, opts) do
    if Keyword.has_key?(opts, :config),
      do: Keyword.put(event_opts, :config, Keyword.fetch!(opts, :config)),
      else: event_opts
  end

  defp channels_event_opts(opts), do: Keyword.get(opts, :channels_event_opts, [])
end
