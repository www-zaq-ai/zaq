# Resource policies

## Foundation status

The internal resolver supports Person/Team policies and current-owner source
policies. Engine exposes validated administration Actions behind the deployment
gate. Back Office editing and confidentiality enforcement are inactive.
`Zaq.ResourcePolicies.ready?/0` returns `false` with no configuration
override. Follow Beadwork epic `zaq-w2e` for delivery, not this guide as a plan.

## Persistence and identity

`Zaq.Permissions.ResourcePolicy` stores one row per canonical resource coordinate.
Its independent nullable `classification_level` and `clearance_level` fields
describe the **target** resource. `nil` means inherit; explicit `0` remains an
override. Both values are nonnegative PostgreSQL integers. Resource coordinates
are immutable after insert, and `lock_version` fences concurrent edits.

The schema uses Ecto integer casting and number validation for `0..2_147_483_647`.
Integer form strings are accepted under Ecto's standard casting rules (fewer
than 32 bytes); floats, booleans, blanks and out-of-range values are rejected.
Blanks are not converted to nil: resetting an override requires explicit nil.

Policies do not add columns to `ResourcePermission`. That schema continues to
represent ordinary person/team content grants, potentially many per resource.
A policy row is identified by `{"resource_policy", policy.id}`; its
`resource_type`/`resource_id` identify the governed resource instead. Neither
grants on that row nor grants on its target authorize policy administration.

`Zaq.ResourcePolicies.ResourceRef` validates registered coordinates, retaining
existing ACL type names rather than the aliases in `resources.query`. Validation does not establish
that a target exists or authorize its use. The explicitly registered `default`
agent/provider identities are not a fallback for an invalid configured ID.

### Documents and folders belong to the data source

Document/file and folder policies reuse the **same target identities as source
Resource Permissions**, including files that have never been ingested. Mounted
Storage uses `%Zaq.Storage.StorageEntry{id: catalog_uuid}` / `{"storage_entry",
catalog_uuid}`. File/folder kind and verified ancestry remain Storage-owned; a
separate policy-only `source_file`/`source_folder` encoding is not used. Paths and
display names are not identity, and ancestry is not stored on the policy row.

Current Disk ancestry comes from the owner-routed `data_source_ancestry` read, not
an ingestion row or a parsed materialization handle. The Storage-verified response
uses the same `storage_entry` UUID targets as source ACLs and returns complete
nearest-parent-first ancestors plus a parent-edge revision. Same-parent rename
preserves that revision; an ancestor move invalidates it. A previously signed
Record can remain signature-valid while its ancestry is stale, so resolution must
refresh or compare with the current owner response. See the
[Disk ancestry contract](channels.md#verified-disk-source-ancestry). This read does
not implement folder-policy inheritance or authorize policy mutations.

`Zaq.Ingestion.Document` holds derived content. Its existing `{"document", row_id}`
ACL coordinate is unchanged, but it is **not** an independently editable
confidentiality target. Neither indexing, reingestion, nor an ingestion permission
grant creates a competing policy authority. No ingestion-row fallback or separate
legacy identity treatment is provided by this WIP feature.

The assigned PR-02 source resolver will bind ingestion-document references to the
verified originating source permission target. External providers must retain
provider + configuration + stable source record scoping through their owner's
verified mapping; an ingestion source string or unsigned metadata is not proof.
`ResourceRef.data_source/3` represents that same native permission target as
`{"data_source", encoded_id}`. The versioned, reversible ID uses byte-length-prefixed
provider, canonical configuration ID and exact native ID; it introduces no generated
identity or policy-only entity. Native IDs retain their UTF-8 bytes, including slashes,
delimiters and whitespace, up to 2,048 bytes. `decode_data_source/1` recovers the scope;
validation does not prove provider availability, current ownership or read access.
Disk cannot use this encoding: its target remains the `storage_entry` UUID.

Google Drive supplies a [fresh owner graph](channels.md#verified-google-drive-source-ancestry);
SharePoint remains unsupported. `ResourceRef` still rejects an ingestion row as an
independently editable target. `SourceResolver` can instead follow its durable
verified binding; absent or malformed bindings return `:unresolved_source`, never
a guess from an existing source string or metadata.

Both fields resolve independently: explicit **source-file** override > nearest
explicit ancestor-folder override > default. An unset classification may inherit
while clearance remains explicit, or vice versa. For genuine multiple-parent
sources, resolve the nearest explicit value per branch, then take the maximum;
an explicit file field wins. An unset branch does not raise another branch's explicit
value to the default: the default applies only when no branch contributes an explicit
value for that field. Ingestion rows and indexed chunks/extracts have no separately
editable override or authority to weaken their source. Lifecycle and enforcement
are separate concerns.

Moving a mounted Disk entry between folders compares its effective classification
and clearance before and after the move. A change to either level requires the
current BO role's `edit_resource_policies` capability in addition to the ordinary
move rights. Descendants inherit through the moved entry or have a nearer override.
Managed moves preserve the entry UUID and its policy. Deleting and recreating a
Disk path creates a new identity; it does not restore the deleted entry's policy.

Successful Drive moves and deletions, and changes observed through an active
watch, invalidate known ancestry in the connector's catalog. Removals leave
tombstones. A fresh, complete owner proof can replace those facts; a sparse
update cannot. Policy resolution always asks the owner and fails if current
ancestry cannot be verified.

Version-2 Record provenance binds source scope, kind, direct parents/revision and
the opaque materialization handle. `Provenance.verify_source/2` returns only these
source facts; it does not resolve policy or prove current source existence. Before
policy use, the owner must refresh or verify the current identity and revision.
Version-1 signatures always require that refresh, even when unsigned metadata or
extra signed claims resemble v2. See [signed source identity](ingestion.md#signed-source-identity).

## Internal lookup and defaults

`Zaq.ResourcePolicies.fetch/1` is an internal security-resolution primitive, not a
BO endpoint or an authorization grant. It distinguishes invalid coordinates from
a valid coordinate with no policy. Database failures propagate instead of becoming
an unset policy. Target existence remains the owning domain's responsibility.
This internal coordinate lookup is not a hierarchy resolver or an existence check:
a caller must establish verified source identity before using it for resolution.
An unresolved ingestion reference is an error, never an absent row/default policy.

`Zaq.System.get_confidentiality_defaults/0` reads both defaults in a single
query. Each absent value initially resolves to zero. A malformed persisted
value, including null, returns an error.

## Engine administration

Build confidential Engine events with `Zaq.Engine.Events.build_resource_policy_event/3`
and dispatch through `NodeRouter`. The request contains data; the event actor
supplies the Back Office identity. A current role capability is required even
when the caller has ordinary source ACL bypass. The Engine routes return
`:resource_policies_unavailable` while readiness is false.

- `:read_resource_policies` accepts 1–50 targets and returns an explicit policy
  or `nil` for each verified target in request order. An invalid target fails
  the batch. It requires `view_resource_policies`.
- `:create_resource_policy` requires `add_resource_policies`. It rejects an
  existing policy on the same target.
- `:update_resource_policy` requires `edit_resource_policies` and the row's
  `expected_version`. Omitted fields stay unchanged; `nil` resets a field to
  inherit; `0` is an explicit override. A stale version returns `:conflict`.

A target contains `resource_type` and `resource_id`. A Disk target also needs
its exact `disk_config_id`. Indexed document targets are resolved through their
persisted binding; responses identify the canonical source and its policy.
The owner verifies current existence, including for files that are not indexed.

Clearance overrides are configurable only for People, Teams, AI providers, MCP
endpoints, Agent Tools, and communication or data-source channel configurations.
Channel clearance belongs to the exact `channel_config` ID, not a provider or
retrieval subchannel. Tool targets use `agent_tool` and the exact stable key
from the Agent tool registry. An Agent has no configurable clearance. Requests that
supply clearance for an ineligible target return `:unsupported_clearance`; editing
classification never clears a retained value. Existing source policy resolution
and move checks still use both stored fields.

`:read_confidentiality_defaults` requires `view_resource_policies`.
`:update_confidentiality_defaults` requires `manage_confidentiality_defaults`,
both default levels and the `expected_version`. The version starts at zero
when absent. System commits both levels, the next version, and a per-version
audit record together. Each audit record contains the BO user ID and the
before and after defaults and versions.

## Scoped policy visibility

Policy visibility grants are separate from content permissions and BO
administration. An exact grant uses the verified owner's resource type and ID
and can apply to a Person or Team. A type-wide grant must explicitly select one
governed type and applies only to a Team. For Disk and external sources, the
verified owner determines whether the target is a file or folder.

The internal visibility predicate checks the active Person's persisted
membership and excludes the system Everyone team. It does not disclose
classification or grant access to content on its own.

Confidential Engine list, grant and revoke Actions require the distinct
`manage_resource_policy_visibility` BO capability. A grant retry returns its
existing ID; revocation checks the addressed grant ID so it cannot remove a
replacement grant. Each committed change writes an audit row in the same
transaction. The list is bounded to one exact resource or explicit resource
type and returns a cursor when more grants are available.

`resources.query` exposes a `resource_policy` descriptor. A trusted Person with
an explicit grant sees the canonical target and its classification override.
The confidential BO policy-query event requires current `view_resource_policies`
and can also return the policy ID, clearance override and version. The Agent
query does not inherit BO authority or honor a permission-bypass flag.

Counts and offset pages use only currently verified, visible targets. An exact
indexed-document filter resolves to the same canonical source target. If a
search exceeds the budget for candidate rows or live source checks, it returns
`:policy_query_scope_too_broad` without a count or partial page. Narrow the
search by target type or ID. Policy query results remain gated on readiness.

## Internal source resolution

`SourceResolver.resolve/2` and `resolve_many/2` refresh each distinct source route
through the confidential Channels ancestry operation before reading policies.
Inputs may be a complete signed source Record, an external native coordinate, a
`SourceBinding`, or an indexed Document. Documents are reloaded by ID; supplied
struct fields do not override persisted bindings. A binding is a locator, not
current ownership proof or a permission grant.

A bare `storage_entry` UUID returns `:source_route_required`: its policy identity
does not select a connector configuration. Supply an owner-issued Record or a
binding with its verified route. The resolver never chooses a default Disk
configuration, parses a materialization handle, or uses cached catalog facts as
current ancestry. Disabled or unavailable origin routes fail rather than borrowing
another alias. V1 or incomplete signed Record inputs require owner refresh first.

Ordinary callers retain current source-read authorization. A trusted server context
may explicitly bypass source ACL checks, but never source identity, root or graph
validation. Validated target and ancestor policies are read in bounded batches,
and both System defaults are read once per request. Missing policies may inherit;
missing proof, malformed defaults and database failures are errors, not defaults.

`SourceInheritance` validates complete rooted graphs and calculates each field
without I/O. `SourceResolver` results contain the canonical source resource, effective levels,
stable tied contributor coordinates and the owner's parent revision. Revisions
attest snapshots only; later security decisions must refresh again. Contributor
coordinates are internal provenance, not authorized policy-row disclosure.

## Internal Person and Team resolution

`Zaq.ResourcePolicies.Resolver.resolve/1` resolves a Person or Team struct or
registered coordinate. `resolve_many/1` shares identity, team, policy and default
reads across a batch; results are keyed by normalized requested coordinates.
Merged Person coordinates resolve to the surviving Person and its current policy.
The result's `resource` identifies that canonical subject.

Classification and clearance are computed independently. Each is the maximum of
the Person's own explicit-or-default contribution and those of their current
persisted Teams. Teams resolve only their own explicit-or-default contribution;
there is no nested-team inheritance or synthetic Everyone membership. Explicit
zero remains an override, not a value raised to the global default. An unset
field on any contributing subject uses the current default for that field.

Resolution reloads membership rather than trusting a supplied Person's `team_ids`.
A confirmed deleted membership Team contributes nothing; a missing requested
Person or Team fails the batch with `:not_found`. Database failures propagate,
and malformed defaults return `:invalid_confidentiality_defaults`. No result is
cached across calls. Membership and policy mutation guards remain separate work;
this read operation grants neither administrative authority nor content access.

Results contain the two effective levels and a `sources` map listing all tied
contributor coordinates per field, with duplicates removed and stable ordering.
These coordinates identify contributing subjects, including subjects using a
default; they are not public policy records or authorized source descriptions.
Names and source metadata are not included. Routed consumers must authorize source
visibility before exposing provenance. This internal resolver does not activate
confidentiality enforcement or a user-facing policy-management surface.

## Internal administration

Only BO Users administer policies through their current persisted Role
capabilities, documented in [BO auth](bo-auth.md). The `ResourcePolicies` domain
boundary delegates capability evaluation to shared `Accounts.BOAuthorization`:
`view_resource_policies` for `read/2`, `add_resource_policies` for `create/3`, and
`edit_resource_policies` for `update/4`, including reset. Authentication occurs
before protected policy/target lookup. An add-only role cannot overwrite or edit
an existing policy, and edit authority does not grant view authority.

People and Teams are **policy subjects**, not administrators. Their classification
and clearance levels govern runtime confidentiality; high clearance, content ACL
management and People's portal permissions cannot administer policies. A Person
needing administration receives separate BO access with an appropriate Role;
there is no User–Person linkage or BO principal in ResourcePermission. Role and
capability assignment remains super-admin-only through existing guarded Accounts
administration. There is no Person/team policy grant, creation/admin scope,
automatic creator grant, policy grant/revoke API or administrator bootstrap.

Internal `create/3` validates a native target's existence and atomically inserts
the policy without writing any ResourcePermission rows. A duplicate Add fails
rather than overwriting a policy. Source-target existence resolution is deferred to its
owning source-resolution increment; a source reference alone is not enough to
create a row. Even a valid Storage catalog UUID does not enable source mutation
in this foundation. Both source creation and edits return `:unresolved_source`
until owner verification is available. An ingestion row's existence cannot
substitute for that verification.

Internal `read/2` and versioned `update/4` recheck current BO operation authority.
Resetting an override to nil retains the policy; ordinary content ACLs are unchanged.
Unsupported ingestion-target rows cannot be read as valid policy or edited/reset
through these operations, even by a privileged BO user. Changeset validation also
rejects ingestion-row targets. Source writes still require owner verification;
schema coordinate validation alone does not grant permission to mutate a source.
There is no policy deletion or public policy administration endpoint in this
increment. Database errors propagate rather than being treated as defaults.

These are domain operations for trusted code, not deployment-readiness grants.
Subsequent external Engine Actions must enforce readiness **as well as** domain
authorization before exposing any policy mutation/default editor. Direct domain
tests do not activate the product.

## Subsequent enforcement boundaries

Routed BO administration and ResourceQuery policy-record disclosure will reuse
the same current BO role authorization, not Person/team policy ACLs. Internal
policy resolution for ordinary Person/portal content access remains separate and
does not require administrative BO authority. Clearance escape for the requesting
BO user is issued by `Events.TrustedContext.from_bo_actor/1`; it grants neither
policy administration nor content permission and must not bypass recipient channel,
agent, AI-provider or MCP clearance. These consumers are not implemented by the
foundation primitives above.

Record hydration will evaluate permissions before confidentiality and attach
trusted effective levels before disclosing content/handles. Existing bearer-handle
and source-specific redemption contracts remain owned by
[Materialization](materialization.md); policies do not put authorization grants in
handles. Runtime enforcement and fresh queued-ingestion hydration are subsequent
increments, not guarantees of this persistence-only change.
