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
