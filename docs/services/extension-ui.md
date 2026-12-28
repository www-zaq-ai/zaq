# Back Office UI Extension wire contract

The shared protobuf in [`priv/proto/gateway.proto`](../../priv/proto/gateway.proto)
defines the frozen 24-message UI contract for the authenticated Gateway `Connect`
stream. The transport offers and selects `ui.v1` exactly, using the existing
protocol 1 carriers; a renderer version does not select a wire contract.
See [Gateway licensing](addons.md#gateway-licensing) for its configuration.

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

System Configuration lists authorized declarations from `system-config.tabs`.
A link such as `/bo/system-config?tab=ext.analytics.settings` mounts the
registered contribution for that provider. Switching tabs closes the view
scope and discards its draft. Removing a declaration or losing authorization
returns the operator to native settings. Provider submissions use the Gateway
interaction path and never change native settings directly.

## Exchange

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
busy before sending. Discover gets five seconds; reads ten; mutations and
uploads thirty; and Fetch thirty-five.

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

With the pinned Gateway inventory launcher in `GATEWAY_UI_INVENTORY_FIXTURE`,
run the split-node check with:

```sh
mix test --only ui_split_node_fixture test/zaq/engine/extension/rust_interoperability_test.exs
```

The check sends confidential BO client requests from a separate Erlang node.
The Engine uses its real managed Gateway stream, rejects a gesture from a
different BO session, and drops view scopes when the originating node stops.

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
