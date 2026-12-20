# Offline Disk mount-identity upgrade

This maintenance operation binds clean legacy trees to verified physical roots and
removes all source and indexed-document grants for ambiguous trees and orphan
identities. It retains files, indexed content, UUIDs and unrelated grants. It does
not migrate confidentiality-policy data or copy old grants onto fresh identities.

## Prerequisites

- Retain coordinated database and storage-volume backups and a tested restore
  procedure. This is an authority-changing operation, not a schema-only migration.
- Stop **all** old and upgraded ZAQ application nodes, Disk access, ingestion,
  Oban/watch/sync/projection workers, config/grant writers, and external filesystem
  writers. Prevent automatic restarts during maintenance.
- Use a fresh maintenance BEAM from the matching upgraded checkout/image, with Mix,
  deployment runtime configuration, database credentials and all storage mounts.
  Do not run this task in a live IEx application or an old image.
- Apply the schema migrations with application writers still stopped. Migrations
  do not inspect files, bind identities, remove grants or send notifications.

The confirmation flags acknowledge these operational facts. The task cannot prove
that remote nodes or filesystem writers have stopped. SQL locks exclude database
inserts/updates/deletes, **not** filesystem activity. Do not acknowledge the flags
unless the operator has established the prerequisites.

## Preview, review and apply

The task starts Repo dependencies only; it refuses an already-running ZAQ app.
Run with the deployment's actual Mix environment and configuration. The following
schematic commands use `MIX_ENV=prod`; the apply placeholder must be replaced with
the exact fingerprint from the reviewed preview.

```sh
MIX_ENV=prod mix storage.upgrade_mounts --offline --writers-stopped --backup-confirmed
```

Review the complete affected-tree/entry/orphan/document/grant list and separate
counts. Unresolved source coordinates, unsafe paths, damaged graphs or exceeded
limits refuse the operation; they are not a successful empty cleanup. Correct
unsupported evidence deliberately and preview again. Do not guess ownership or
silently normalize identities to make a preview pass.

```sh
MIX_ENV=prod mix storage.upgrade_mounts --offline --writers-stopped --backup-confirmed --apply --expect REVIEWED_64_CHARACTER_FINGERPRINT
```

Preview and apply acquire the same advisory transaction lock and fixed-order table
locks. `--lock-timeout` accepts positive milliseconds (default 5000, at most 600000).
A concurrent runner, lock timeout or changed fingerprint refuses rather than
blindly retrying. Investigate remaining writers and preview again while offline.

Within one protected transaction, apply re-collects owner-verified facts, checks
the reviewed fingerprint, binds complete clean trees, revokes every classified
source/indexed grant, and records immutable original facts plus Engine notification
intent. Failure rolls back the complete transaction. A saved run is checked before
any rescan; an exact retry reuses its original report, including pre-revocation
grant counts. It does not repeat cleanup or adopt ambiguous UUIDs.

## Publication and restart

Only restart the upgraded services after successful cutover and the deployment's
stale-job/recovery checks. Never restart incompatible old nodes against this data.
Ambiguous UUIDs remain unresolved. Recovery uses fresh owner-verified identities
and deliberate grants, not automatic adoption or grant copying.

Publication is attempted through a confidential Engine event only after commit.
An offline maintenance BEAM may have no Engine route. A publication failure does
not undo cleanup or lose the saved report. Once Engine is online, retry the saved
intent from a trusted maintenance console:

```elixir
Zaq.Storage.MountUpgrade.Executor.publish_saved(skip_permissions: true)
```

Engine creates durable ordinary notification-log receipts for current persisted
BO administrators. Channels are optional; Engine and BO suffice for viewing.
No admins leaves the intent pending for a later retry. Do not rerun grant cleanup
to retry notification delivery. If embedding the executor inside another producer
transaction, publication is deferred until that outer transaction commits.

## Rollback

Before commit, transaction failure leaves no partial bindings, revocations or
report intent. After commit, restore only the coordinated pre-cutover database and
filesystem backup with every writer stopped. Do not roll schema back underneath
bound entries or discard recorded report facts; migrations refuse that data loss.
Restoring old binaries alone is not a rollback or a grant-recovery procedure.

Upgraded ingestion refreshes valid legacy Records through their owner before
materialization and permission import. A queued path that resolves to a fresh
native identity fails terminally; do not retry it as grant recovery. Re-ingest the
new owner-verified Record after deliberate authorization. Stable legacy identities
use current owner permissions, not queued snapshots. Direct v1 capability reads
remain compatible, but cannot make an old identity current again.

Process-crash and concurrent-runner tests exercise rollback before commit and
saved-report replay after commit. These checks do not waive the operational stop,
backup or upgraded-binary requirements. Feature deployment/review gates remain
tracked under `zaq-w2e.48.4` and `zaq-w2e.44`.
