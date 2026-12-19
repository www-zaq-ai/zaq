# Notifications Service

## Overview

The Notifications service is ZAQ's single exit point for all outbound
communication — email, Mattermost, or any future channel. Callers build a
`%Notification{}` struct and call `Notifications.notify/1`. Everything else
(routing, filtering, logging, delivery) is handled internally.

Delivery is inline: `notify/1` resolves adapters, tries each channel in sequence,
records all outcomes in `notification_logs`, and returns the final selected
channel when delivery succeeds.

---

## Data Flow

```
Caller
  → Notification.build/1              ← validates and constructs struct
  → Notifications.notify/1            ← filters enabled connectors/bridges,
                                          creates NotificationLog (status: pending),
                                          tries each channel sequentially
      → Channels.Api :deliver_outgoing           ← platform-specific delivery
      → NotificationLog.append_attempt/4         ← records each attempt
  → NotificationLog.transition_status/2          ← sets final status: sent/skipped/failed
```

---

## Key Modules

### `Zaq.Engine.Notifications` — context / entry point

The public API. All callers go through this module.

```elixir
@spec notify(Notification.t()) :: {:ok, notification_result()} | {:error, notification_result()}
```

- `notify/1` — only accepts a `%Notification{}` struct (use `Notification.build/1` first)
  - Returns `{:ok, %{status: :skipped}}` when `recipient_channels` is empty or no channels are configured/enabled
  - Returns `{:ok, %{status: :sent, channel: platform, channel_identifier: identifier}}` when a channel succeeds
  - Returns `{:error, %{status: :failed}}` when all configured channels fail

Notifications filter recipients by enabled, non-archived matching connectors and
configured bridges. Channels validates exact scope again at delivery. Each
connector owns actual transport selection inside its existing `send_reply/2`;
there is no separate notification preflight or transport-resolution protocol.

Application-facing email recipients and messages use platform `"email"`.
Notifications preserve the selected PersonChannel's `channel_config_id` through
filtering and the outgoing message; results and attempt logs retain that platform.
EmailBridge alone resolves receiving origins to sending connections and applies
its existing unbound-delivery default policy. Engine does not rewrite an origin
ID into a sending connector ID. Configured bridges are owned by Channels rather
than a notification adapter registry. Profile emails become ordinary scoped
PersonChannels at creation/update; notification delivery has no profile-email fallback.

### `Zaq.Engine.Notifications.Notification` — struct

```elixir
@spec build(map()) :: {:ok, t()} | {:error, String.t()}
```

Required fields: `subject`, `body`.
Optional: `recipient_channels`, `sender` (default `"system"`), `recipient_name`,
`recipient_ref`, `html_body`, `metadata`.

Each channel must be `%{platform: String.t(), identifier: String.t()}`.
An optional positive `channel_config_id` selects its connector; Person-derived
recipients always carry their stored scope. BO-account email has no Person link
and uses the bridge's unbound delivery policy.
Empty `recipient_channels` is valid.

`recipient_ref` type: `{:user, integer()} | {:person, integer()} | nil`

### Durable maintenance reports

`Notifications.record_admin_report/3` records version-one report text and a pending
publication intent under a stable producer key. Exact key/text retries return the
same record; changing the text returns `:report_key_conflict`. The producing domain
owns structured report data and renders the complete subject/body. Engine treats
that text as opaque and does not truncate it or interpret source identities.

This API requires explicit trusted `skip_permissions: true` options. It performs
no delivery and can participate in the coordinated maintenance transaction that
writes the producer's report and cleanup results. The Disk upgrade producer and
its atomic cleanup remain tracked under `zaq-w2e.48`.

After commit, `publish_admin_report/2` creates ordinary notification logs for current
BO users whose persisted role is `admin`. The Engine `:publish_admin_report` event
accepts a persisted `report_id`; authorization comes only from top-level trusted
event options, never request/actor role, recipient or bypass fields. Runtime
cross-role calls use NodeRouter. Publishing inside a caller transaction returns
`:report_not_committed`; no eligible admins returns `:no_admin_recipients` and
leaves an unpublished report pending.

The report-row lock, receipt insertion and published transition share a transaction.
A database-unique report/user key on `notification_logs` makes those logs the
durable receipts. Logs are persisted even for users without recipient addresses;
ordinary empty-recipient `notify/2` calls still skip without a log. Publication
means BO-visible receipts exist, not that external delivery succeeded. Existing
shared authenticated BO log visibility is unchanged.

`deliver: false` persists BO-only receipts. A later call resumes pending logs through
the existing notification delivery pipeline, reloading each recipient's current
role/address first. Deleted or demoted users receive no outbound attempt. Each
attempt locks its saved log in a separate delivery transaction, outside the
producer's transaction. Terminal logs are not resent. Channels absence, RPC exits
or transport failure cannot erase committed report text or receipts. A crash after
an external send but before its status commits can repeat external delivery;
receipt uniqueness is not an exactly-once transport guarantee.

### BO audit-log reads

`Notifications.list_logs/2` and `get_log/2` revalidate the current authenticated BO
actor before reading shared logs. The Engine `:list_notification_logs` and
`:get_notification_log` events take that identity from `event.actor`, never request
fields or a permission-bypass option. Browsing is not restricted to admins or to a
log's recipient; outbound recipient selection is a separate contract.

The BO log page dispatches confidential Engine events and requires only Engine,
not Channels. Neither query invokes a delivery bridge. Pagination, trimmed
case-insensitive recipient filtering, full payload detail and threading display
retain their existing behavior. List replies carry table summaries; complete bodies
and threading are loaded only for detail, not copied into every paginated reply.
Pages have 1–100 rows, offsets at most 1,000,000,
and valid UTF8 filters at most 256 graphemes/1024 bytes; SQL wildcard semantics are
preserved. Invalid queries return `:invalid_notification_log_query`; invalid or
deleted detail IDs return `:not_found` rather than a cast exception.

If Engine fails after mount, the page hides cached rows and selected detail behind
its service-unavailable state. Missing details and invalid filters use the existing
BO error flash. Delivery failure, absent connectors and missing Channels do not
prevent reading an already-saved log or its complete maintenance-report body.

### `Zaq.Engine.Notifications.NotificationLog` — Ecto schema

Audit log for notifications with recipient channels and explicit durable maintenance
reports. The full payload (subject + body) lives here.

Status lifecycle: `pending → sent | skipped | failed`

```elixir
@spec create_log(map()) :: {:ok, %NotificationLog{}} | {:error, Ecto.Changeset.t()}
@spec append_attempt(integer(), term(), term(), :ok | {:error, term()}) :: :ok
@spec transition_status(%NotificationLog{}, String.t()) ::
        {:ok, %NotificationLog{}} | {:error, :invalid_transition | :stale_record}
```

- `create_log/1` — inserts a new log record (status defaults to `"pending"`)
- `append_attempt/4` — atomically appends platform, identifier, status, error, and timestamp to `channels_tried`
- `transition_status/2` — enforces state machine; uses `update_all` with a
  `WHERE status = current_status` guard to handle concurrent updates

### `Zaq.Engine.NotificationAdapter` — behaviour

```elixir
@callback send_notification(identifier :: String.t(), payload :: map(), metadata :: map()) ::
  :ok | {:error, term()}
```

- `identifier` — platform-specific recipient address (email, channel ID, etc.)
- `payload` — map with `"subject"`, `"body"`, optional `"html_body"`
- `metadata` — serialisable map; may include delivery hints (e.g. `"email_body"` override)

### `Zaq.Channels.EmailBridge.SmtpSender`

SMTP transport for the email channel (lives in the channels layer — the engine
never touches SMTP mechanics). Delivers via Swoosh/Mailer with
`Swoosh.Adapters.SMTP`. SMTP settings are read at delivery time from
`channel_configs.settings` under provider `"email:smtp"`. Password is stored
encrypted via `Zaq.Types.EncryptedString`.

If no relay is configured, delivery options default to `[]` (Swoosh test
adapter).

### `Zaq.Engine.Notifications.WelcomeEmail`

```elixir
@spec deliver(Accounts.User.t()) :: {:ok, Notifications.notification_result()} | {:error, Notifications.notification_result()}
```

Sends a welcome email to a newly created user. Skipped silently if the user has
no email address. Reads `base_url` from `Application.get_env(:zaq, :base_url)`.

### `Zaq.Engine.Notifications.PasswordResetEmail`

```elixir
@spec deliver(Accounts.User.t(), String.t()) :: {:ok, Notifications.notification_result()} | {:error, Notifications.notification_result()}
```

Sends a password reset email with a reset URL. Skipped if the user has no email
address. Reset link is valid for 1 hour (enforced by the token, not this module).

---

## Configuration

SMTP settings are managed through the Back Office channel config UI (provider
`email:smtp`) and stored in `channel_configs.settings`. The following env vars
are documented in the module as fallback/reference:

| Variable | Default | Description |
|---|---|---|
| `SMTP_RELAY` | — | SMTP server hostname |
| `SMTP_PORT` | `587` | SMTP port |
| `SMTP_USERNAME` | — | SMTP auth username |
| `SMTP_PASSWORD` | — | SMTP auth password (encrypted at rest) |
| `SMTP_FROM_EMAIL` | `noreply@zaq.local` | Sender email address |
| `SMTP_FROM_NAME` | `ZAQ` | Sender display name |
| `SMTP_TLS` | `enabled` | TLS mode: `enabled` / `always` / `never` |

The `base_url` for email links is read from:

```elixir
Application.get_env(:zaq, :base_url, "http://localhost:4000")
```

---

## Files

```
lib/zaq/engine/
├── notification_adapter.ex              # Behaviour contract for adapters
├── notifications.ex                     # Context / entry point (notify/1)
└── notifications/
    ├── notification.ex                  # Struct + build/1 validation
    ├── notification_log.ex              # Ecto schema + status lifecycle
    ├── email_notification.ex            # SMTP delivery helper
    ├── welcome_email.ex                 # Welcome email helper
    └── password_reset_email.ex          # Password reset email helper
```

---

## What's Left

### Should Do
- [ ] Platform eligibility check queries `channel_configs` with `kind: "retrieval"` — a `kind: "notification"` concept does not exist yet

### Nice to Have
- [ ] Additional adapter registrations (Slack, Teams, webhook) beyond email and Mattermost
- [ ] Retry policy per channel (e.g. retry email on transient SMTP errors)
