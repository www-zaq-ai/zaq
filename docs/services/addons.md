# Add-ons

Under **Settings → Add-ons** (`/bo/addons`), super admins can upload an
issuer-signed `.zaqlic`, fetch applicable licenses through the Gateway, and
inspect its license history and entitlements. Detailed Gateway diagnostics are
under **System Configuration → Gateway Enrollment**. See the [Gateway
licensing contract](engine.md#back-office-gateway-licensing) for peer and
transport requirements.

The Gateway owns verification, activation and entitlement enforcement. ZAQ
does not interpret the license file or use it to load modules, views or
migrations. Legacy `.zaq-license` packages are no longer loaded at startup or
accepted in Back Office. Existing files in `priv/licenses` are not read.

## Declarative licensing rehearsal

Gateway registers its licensing UI automatically when license issuer and
Portal binding trust are configured. Set `ZAQ_GATEWAY_UI_LICENSING=true`
on the paired BO node to use the declarative path for Add-ons and Dashboard.
Restart both with builds that negotiate `ui.v1`. A stream that selects
`ui.v1` does not offer the dedicated licensing exchange.
Add-ons mounts the provider's single-file picker and three-column history.
Details open inline. On a normal load, the current license is selected if it
appears on the displayed page. If a snapshot-bound read expires, history
reloads the first page without selecting a license. Dashboard uses the
read-only summary alongside native Gateway health. A failed declarative
request does not retry through the dedicated licensing protocol.

An installation without a configured Gateway runs in basic mode. Add-ons
shows the introduction, examples, and sales links. When a configured Gateway
is unreachable, Add-ons shows the connection status and lets an operator
check it again. Upload, history, and Dashboard licensing data only appear
through their respective authorized Gateway contributions.

When the reachable Gateway verifies that enrollment is incomplete, it offers
a single notice in place of Upload, Fetch and history. The enrollment link
opens the native Back Office route. Once enrollment is verified, Gateway
updates the catalog and Add-ons mounts the licensing controls. Failure to
verify enrollment is reported separately from incomplete enrollment.

This setting is for rehearsal ahead of the coordinated cutover.

See the [extension UI contract](extension-ui.md) for placement, authorization
and mutation handling.

For the opt-in restart test, set `GATEWAY_UI_LICENSING_FIXTURE` to the
current licensing transport fixture documented in Gateway's
`docs/ui-licensing-checkpoint.md`, then run:

```sh
mix test --only ui_licensing_restart test/zaq_web/components/extension_ui_test.exs
```

The test uploads an effective license and stages its renewal through Add-ons.
It restarts the same Gateway build and reconnects to the same isolated ZAQ
settings store without reseeding. Add-ons still shows both history entries,
Dashboard shows the effective license's entitlement count, and the encrypted
license rows are unchanged.

For signed Fetch rehearsal, set `GATEWAY_UI_LICENSING_FETCH_FIXTURE` to the
Gateway transport executable documented under **Pair signed Fetch with the
loopback Portal** in Gateway's `docs/ui-licensing-checkpoint.md`, then run:

```sh
mix test --only ui_licensing_fetch test/zaq_web/components/extension_ui_test.exs
```

In separate sandboxes the staged Add-ons route verifies a successful
Fetch, repeated explicit Fetches on the same page that leave the installed
selection unchanged, and a partial Fetch that applies the current license
but rejects the substituted successor. The fixture uses signed delivery and
a verified loopback HTTPS connection. It does not exercise the live Portal.
