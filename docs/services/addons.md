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

Set `ZAQ_GATEWAY_UI_LICENSING=true` on a staging BO node paired with a Gateway
that advertises the licensing contributions in `ui.v2`. The setting selects
the declarative path for both Add-ons and Dashboard; its default is `false`.
Add-ons mounts the provider's upload and history contributions, and Dashboard
uses the read-only summary alongside native Gateway health. A failed
declarative request does not retry through the dedicated licensing protocol.
This setting is for rehearsal ahead of the coordinated cutover.

See the [extension UI contract](extension-ui.md) for placement, authorization
and mutation handling.
