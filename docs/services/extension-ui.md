# Back Office UI Extension wire contract

The shared protobuf in [`priv/proto/gateway.proto`](../../priv/proto/gateway.proto)
defines the frozen 24-message UI contract for the authenticated Gateway `Connect`
stream. The transport offers and selects `ui.v1` exactly, using the existing
protocol 1 carriers; a renderer version does not select a wire contract.
See [Gateway licensing](addons.md#gateway-licensing) for its configuration.

### Provider Action bindings

The additive `ui.action-bindings.v1` capability requires `ui.v1`,
`actions.v1`, and `actions.providers.v1` on the same active managed stream.
`UiView.action_bindings` (tag 6) associates triggers and read tables with the
view's provider catalog revision. `ActionDescription.provider_access` (tag 5)
is explicit classification from that reverse catalog. `UiControl.READ` does
not classify an Action as read-only.

ZAQ advertises the capability when the host catalog is configured. Bound controls
require an Action in the [Gateway provider catalog](extension-actions.md#gateway-provided-actions)
on the active stream. The Engine resolves each binding against the active catalog
revision and checks the current BO session and view scope before dispatch and
again before delivery. A provider mutation reserves its control once; an
uncertain write is reconciled with an independent authorized read.

The host displays only declared scalar columns, requests one bounded page at a
time, and keeps cursors in the Engine. It refreshes only the tables declared on
a successful trigger. A refresh error leaves the confirmed write receipt
visible. When bindings are unavailable, ZAQ rejects a bound view rather than
exposing its controls through `UiInteract`. Unbound UI and licensing continue
to use `ui.v1`.

When the external Action catalog changes, ZAQ invalidates stale UI Action
bindings. Back Office hosts reload affected main views without rediscovering
the UI manifest or replaying a write. If the read fails, a later catalog change
from the same runtime triggers another authorized read for that host. An
affected drawer closes; opening it again requires a fresh authorized gesture.

### Validation feedback

Gateway authors operator notices and field messages. The host displays an
explicit `notice_content` using its supplied tone. For a `NOT_EXECUTED` receipt
without item results, a notice or inline errors replace the generic warning.
The submitting control stays consumed.
If ZAQ rejects a bound form locally before reserving its write, the operator
can correct the form and submit it again. A rejection after dispatch follows
the receipt and fresh-control rules below.

ZAQ offers `validation.v1` once whenever it offers `ui.v1` or
`actions.providers.v1`. Gateway must select it exactly once on a managed
stream that selects either or both capabilities. ZAQ rejects a missing,
duplicate or standalone selection before dispatch. Health and forward-only
Action streams omit the selection.

`UiBinding.rule_messages` can decorate existing applicable constraints only.
Each `FIELD` outcome needs a unique binding on the submitted form and a
Gateway-authored `UiOutcome.field_message`. Messages must be nonblank plain
text of at most 256 UTF-8 bytes. Gateway can return `NOT_EXECUTED` with a replacement and a notice
for a form-wide error. Field validation uses `validation_present` separately.
Invalid detail cannot override a valid mutation receipt. A field rejection
triggers one authorized render of the original target. Recovery requires a
fresh view and unused control, the same submitting form and control nodes,
and compatible bindings. The host transfers ordinary edits by binding ID
within that form and clears protected values. A denied or stale recovery
read removes the form. Only another explicit submission can send a mutation.

For a bound form, the Engine maps every argument issue through the submitted
trigger's public bindings. If any argument lacks a mapping, it withholds the
whole list. It checks the BO session and live catalog revision again after
the render and requires the same trigger, Action contract and mapping before
installing the replacement. A rejected write leaves the current page of each
unchanged table in place. Only a successful write requests its declared refresh.
Neither `safe_message` nor a matching field name can supply missing feedback.

See [provider validation](extension-actions.md#provider-validation) for Action
diagnostics, argument issues and credit limits.

## What ZAQ and Gateway own

Gateway registers providers and composes their views. ZAQ owns supported
components, native routes, placement and authorization. Only super
admins may see or use contributions, including through direct links. Permission
metadata does not grant access. ZAQ reauthorizes each interaction and does not
send user IDs or role claims to the provider.

The Engine accepts UI requests through confidential `:extension_ui` events.
It checks the current super-admin account, the BO session nonce and the
host-assigned view session. A catalog lookup does not confer access to a
target. The host resolves declared routes and placements before rendering,
then binds the validated controls to that operator and live view instance.
Native hosts release their view scopes when the owning LiveView disconnects.
An editable drawer needs a one-use opening gesture from an editable surface;
a table or Dashboard gesture preserves the read-only ceiling. A mutation
receipt is returned only after a fresh authorization check.

The manifest uses typed declaration roles for contributions, pages, sidebar
entries and System Configuration tabs. Each role limits the fields and
same-provider references it accepts. The host resolves named targets and
never evaluates provider-supplied code, HTML, CSS or arbitrary URLs.

One managed stream can serve multiple registered providers. Gateway selects
the backend by provider ID. ZAQ uses the same catalog and scoped requests
regardless of how Gateway hosts a provider.

## Extension page links

The protected `/bo/extensions/<provider>/<page>` route resolves a page in the
authorized catalog, even if it has no sidebar entry. Named links use local
URLs with percent-encoded public parameters, for example
`/bo/extensions/analytics/reports?id=0&archived=false`. A declaration with
exactly one required parameter may also accept a single positional segment,
such as `/bo/extensions/analytics/reports/0`. Positional and named arguments
cannot be mixed.

The host rejects undeclared, repeated or malformed parameters before
requesting a view. It decodes parameters using their declared scalar types;
`false`, `0` and an explicitly empty string keep their values. An unavailable
or unauthorized page reveals no provider title. Following a named link
renders the destination under a new view scope.

For a sidebar link, declare `MENU` with a label and the ID of a same-provider
`PAGE` that needs no arguments. For example, a Customers link can set
`page_id: "customers"`, `section_key: "data"` and `icon_key: "users"`. The
supported categories are AI (`ai`), Data (`data`), Communication
(`communication`) and System extensions (`system`). Choose an icon key from
the discovery offer; ZAQ renders it with the existing sidebar icon registry.

System Configuration lists authorized declarations from `system-config.tabs`.
A link such as `/bo/system-config?tab=ext.analytics.settings` mounts the
registered contribution for that provider. Switching tabs closes the view
scope and discards its draft. Removing a declaration or losing authorization
returns the operator to native settings. Provider submissions use the Gateway
interaction path and never change native settings directly.

## Exchange

`UiDiscover` can advertise menu section and icon keys independently of placement
slots and renderer versions. The host sends both lists together, with unique
keys and the legacy `system` section and `settings` icon included. A discover
request without either list retains legacy menu support. A request with only
one list is invalid. The lists are bounded to 32 sections and 64 icons; keys
are 1–64 ASCII bytes starting with a lowercase letter and otherwise containing
only lowercase letters, digits or underscores. These offers apply to `MENU`
declarations, separate from the icon keys used in extension page content.
An omitted section or icon independently uses the legacy default. Gateway
omits menus with choices the host did not offer, leaving their declared pages
available. ZAQ rejects a manifest that still contains an out-of-offer choice.

1. **Discover** returns a bounded manifest for the active stream generation.
   The manifest contains shared metadata, not operator data. Render replies
   cannot register navigation.
2. **Render** requests a registered target with declared public parameters,
   an opaque operator scope and a locale. It returns a complete typed view
   with its revision and declared control handles. Rendering is read-only.
3. **Interact** forwards an explicit gesture with the current scope,
   manifest and view revisions, and control handle. A submission carries only
   declared typed values and separate protected UTF-8 bytes, or the exact
   bytes for one declared file field. Secret values and file bytes must not
   appear in UI replies, URLs or logs.

Tags `42` and `43` in the envelope distinguish correlated UI exchange and
Gateway-initiated manifest invalidation. UI requires an encoded envelope capacity
of at least 64 KiB and caps each complete UI envelope at the smaller of the
negotiated limit and 256 KiB. The transport admits up to four exchanges per
generation and at most one per caller. If the writer is occupied, it returns
busy before sending. Discover gets five seconds, reads get ten, and all
mutations, including license Fetch and uploads, get thirty. Mutation receipts
support up to 16 item outcomes. Gateway owns any business limits for Fetch.

The transport fences obsolete results when an invalidation arrives or the stream
changes. With host renderer and placement offers configured, Extension discovers
once per active generation and coalesces invalidations during discovery. It
clears the previous catalog immediately and installs only a validated manifest
for the current context. An empty valid manifest remains available. Catalog
change notifications carry no provider data and cannot grant access. Peer
revisions and handles are opaque and cannot be ordered. The host invalidates
affected scopes on disconnect, handover or lost authorization.

A slot may opt into one fresh render with locally supplied typed arguments
after Gateway rejects a stale read. The stale handle is discarded, and the
fresh render is not retried. If a dispatched mutation loses its outcome, the
host reports uncertainty and reconciles by reading. It never submits again
automatically.
License activation and scheduling remain Gateway responsibilities and do
not depend on a BO view.

## Composable views

A view is a flat list of `UiNode` records with one root. A node carries its
renderer key and the typed data it needs: content, a binding, a control,
a named target, or a grid column count. Named `UiRegion` records hold ordered child IDs. For
example, a table can compose a header, rows and a paging footer from existing
nodes, and a switch and checkbox can use the same input data.

Discover offers exact renderer key and version pairs. The manifest selects
at most one offered version per key. A host registry profile defines which
records, regions and children that renderer accepts. Nested nodes stay
subject to the restrictions of their enclosing view and regions. Adding a
renderer that reuses the existing records requires registry and renderer
support, with no change to the protobuf. Renderer selection grants no access.

`zaq.display.notice` takes an optional title (`UiContent.label`), an optional
tone, and either plain `text` or an ordered `body` of up to 16 inline text and
host-token nodes. Its optional `actions` region holds up to two host links.
`zaq.inline.host-link` and `zaq.inline.host-value` carry a bounded namespaced
key in `UiContent.value.string_value`. Links require a plain label; values
may include a fallback label. ZAQ resolves its own resources after view
authorization. An unknown link renders as text; an unknown value uses the
fallback label when supplied. For example, `gateway.enrollment` resolves to
the native super-admin enrollment route. Messages do not parse templates,
markup, or provider-supplied native URLs.

Providers can replace declarations to reflect installation state. Gateway
uses the existing manifest invalidation to publish a new revision. Each
revision remains independently validated and scoped to the current stream.

The [joint contract decision][profiles] records the initial profiles and
validation rules. `Zaq.Engine.Extension.UI.Registry` holds the host profiles.
The catalog validator checks declarations against the host offers, and the view
validator checks the bounded graph, native composition, bindings and inherited
scope before returning controls. These checks do not authorize an operator.

`ZaqWeb.Components.ExtensionUI.Renderer.offers/0` lists the exact profiles
implemented in native BO. A table's `header` and `body` regions become native
table rows. Each row's `cells` region determines the cell order, and the table's
`footer` region renders paging controls below the table. The entire graph comes
from one render request. To add a wrapper that needs only existing node fields
and named regions, add its profile rules and a native binding, then verify both
negotiated support and rejection when the offer is absent.

Validation support alone does not advertise a renderer. The native parity
profiles add stricter region rules for inline detail, compact tables and file
forms without changing existing keys. An inert button has no control handle.
An optional result label decorates the matching ordinal of a validated
mutation receipt; it cannot change the status or survive rejection of the
replacement effect. A host retains authorized labels within the same receipt
scope across refreshes. When that scope changes it uses the receipt's
ordinal and status alone, if the receipt is still authorized.

BO offers the compact history, detail, upload, and summary profiles through
`ExtensionUI.Renderer`. It adapts them to the shared design-system components.
Read-selection buttons expose the selected state supplied by the validated
profile. The inline file submit becomes available only when its local picker
has a valid entry.

Discover and Manifest each allow 64 renderer entries. The host validates a
view within the negotiated envelope limit, with at most 256 nodes, eight
levels, four regions per node, 256 total regions and 255 child references.
Each non-root node must have one parent. Gateway pages large histories and
license details within those bounds. If an item cannot fit, Gateway reports
`TOO_LARGE` instead of silently omitting data.

Forms scope inputs and submit controls across their named regions. An omitted
optional value differs from explicit `false`, zero or an empty selection.
Public parameters, value inputs and file inputs use explicit binding roles.
The host enforces mandatory password protection independently of the
provider. Stronger protection for text and textarea requires the exact `@2`
profile. Protected text cannot travel as an ordinary value or have an
initial value. Submitted file bytes are opaque, nonempty, and bounded by the
declared limit and the 32,768-byte host ceiling. A
named link has a page target and cannot carry a control. Drawers opened by a
table read or from the Dashboard inherit the read-only restriction, including
on replacement.

Native forms send password fields and protected `text@2` or `textarea@2`
under a Phoenix-filtered parameter name. The host encodes the exact submitted
UTF-8 bytes separately from ordinary values and replaces protected inputs
after a submit. It retains only ordinary edits for the current view and
disables browser recovery of submissions. An empty numeric or date control
omits that value; a cleared multiselect submits an explicitly empty selection.

File pickers are scoped to one installed view. Only a bound submit consumes
the bytes of a complete upload. Closing or replacing a view cancels its
uploads, including completed files that have not been submitted.

Confirmation uses a dedicated scoped accept handle. The host owns the
dialog and Cancel sends nothing. Accept requires a fresh authorized user
gesture with no submission, including an empty one. A reply can carry one
effect and an independent mutation receipt. An acknowledgment, validation
result or drawer close requires an explicit `true` marker. Validation details
are keyed by binding; mutation item outcomes are keyed by ordinal. If
invalidation crosses a sent mutation, ZAQ drops obsolete UI effects while
retaining known correlated results for a still-authorized operator.

## Wire verification

Mirror the jointly reviewed Gateway schema byte-for-byte, then use the
[pinned protobuf generator](engine.md#wire-contract-and-generated-bindings) for Elixir.
`test/support/extension_gateway/ui-wire-24.json` contains the current Gateway
vectors. `ui-zaq-wire-24.json` contains the matching reciprocal vectors.
Both peers test unknown envelope tags and truncated invalidations directly.
Carrier 41 and the former licensing field names are reserved in both envelopes.
Retired tags cannot supply a required field in the current contract. Codecs can
differ in their handling of unknown fields, so cross-peer checks compare the
recognized data in those cases.

Wire checks cover operation tags, typed value presence, correlation and exact
file bytes. Invalid trees and inputs can still decode successfully. Runtime
validation belongs after decoding and before rendering or dispatch.

For managed validation pairing, build the matching Gateway fixture with
`cargo test --locked --features ui-fixture --test provider_fixture --no-run`.
Set `GATEWAY_PROVIDER_FIXTURE_BINARY` to the absolute path of the executable
reported by Cargo. In the ZAQ checkout, run:

```sh
MIX_TEST_PARTITION=_contractref \
  mix test --include managed_provider_fixture \
  test/zaq/engine/extension/provider_rust_interoperability_test.exs
```

Use `--only validation_pair` for the two recovery cases. The fixture serves
both native and bound forms. Its public bindings `fixture_count` and
`fixture_enabled` map to the Action arguments `count` and `enabled`.
The tests check a failure larger than 512 bytes, session isolation, fresh
controls, single-use submission and the number of committed changes.

With the pinned Gateway inventory launcher in `GATEWAY_UI_INVENTORY_FIXTURE`,
run the split-node check with:

```sh
mix test --only ui_split_node_fixture test/zaq/engine/extension/rust_interoperability_test.exs
```

The check sends confidential BO client requests from a separate Erlang node.
The Engine uses its real managed Gateway stream, rejects a gesture from a
different BO session, and drops view scopes when the originating node stops.

With the same launcher, the sidebar cases opt into `ZAQ_UI_MENU_FIXTURE=1`
on their own fixture process and cover both current and legacy discovery:

```sh
mix test --include ui_inventory_fixture test/zaq_web/components/extension_ui_test.exs
```

The [isolated browser matrix](../e2e-testing.md#extension-ui-and-licensing-isolated-no-reset)
exercises these scopes through the native BO routes with synthetic Gateway fixtures.

Set `GATEWAY_UI_COMBINED_FIXTURE` to the combined launcher documented in
Gateway's `docs/ui-licensing-checkpoint.md`, then run:

```sh
mix test --only ui_combined_provider_fixture test/zaq_web/components/extension_ui_test.exs
```

The test renders Licensing, Inventory and Audit on one stream. It verifies
that a licensing upload and later Audit revocation leave Inventory working,
and that Dashboard still reads the effective license after rediscovery.

[profiles]: https://gl.eweev.com/eweev/zaq/commercial_gateway/-/work_items/3#note_238924
