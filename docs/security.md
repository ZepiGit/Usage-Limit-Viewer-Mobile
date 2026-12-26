# Security

Usage Limits connects directly to providers using your OAuth credentials or API keys. If you connect a [CLIProxyAPI server](cliproxyapi.md), the accounts on it are read through that server instead, as described [below](#cliproxyapi-server). There is no app account, backend, analytics or crash-reporting service. Browser sign-in happens on the provider's page, outside the app; the app receives an authorization result rather than your password.

## What needs protecting

Some provider scopes permit more than quota reading, including inference. A stolen credential can therefore expose account capabilities beyond the numbers shown here. The app uses credentials for profile, quota and balance reads, token renewal, and an explicitly requested Codex reset-credit redemption. It sends no prompts or inference requests.

The storage design protects against other ordinary apps and copied credential files. Someone holding an unlocked phone can see the app's account labels and readings. A rooted device or compromised operating system is outside this protection: code running as the app can use its credentials.

## Storage boundaries

On Android, `KeystoreCredentialStore` encrypts each credential record with AES-128-GCM using the platform-default key size. The nonexportable key lives in Android Keystore under `usage_limits_credentials_v1`; encrypted records live in private `usage_limits_credentials` preferences. The platform generates a fresh random IV for each encryption. The IV is stored with the ciphertext, and authentication failure makes the record unreadable. Writes complete synchronously before success is reported.

The key does not require a biometric prompt or recent unlock, so scheduled refresh can use it while the phone is locked. Hardware-backed key protection depends on the device. This protects key material from export; it does not stop a compromised app process from requesting decryption.

On iOS, credentials live in Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. They become available after the first unlock following a restart and remain usable for background refresh. The device-only setting prevents credential migration to another device. The widget extension has no credential access.

Android Room tables and iOS account files contain metadata, credential references and cached readings. Widgets read presentation data from the local cache or App Group snapshot. Notifications can show account names, usage and balances. Android requests that credit pins stay off the lock screen unless you opt in. Selecting a credit account for the iOS Credits Lock Screen widget can expose its name and balance to anyone who can see the screen. These surfaces carry no tokens or keys, but account metadata and usage are still private information.

Android disables cloud backup and device transfer for app data using `allowBackup=false` and exclusion rules. iOS device-only Keychain items do not migrate through backup or transfer. Reconnect accounts on a replacement device. Uninstalling Android removes accounts, encrypted credentials and widget configuration; see [upgrade instructions](release.md#preserving-data-on-upgrade).

## CLIProxyAPI server

This connection is optional. The management key of a CLIProxyAPI server gives full control of that server, including every provider sign-in stored on it. CLIProxyAPI offers no read-only key, so connect only a server you run or trust.

- **Where the key is:** encrypted with the Android Keystore or in the iOS Keychain, like other credentials. It is not part of settings, account files, backups, widget data, logs or error texts.
- **Where the key goes:** only to the address you entered, over HTTPS, in the `Authorization` header. The app follows no redirects for these requests and does not repeat them. Changing the address asks for the key again and clears the stored credential file names of the previous server.
- **What the app asks for:** the account list (`GET /v8/management/credentials`) and `POST /v8/management/requests/api-call`. The second one makes the server send a request to a provider with a sign-in stored there. The app allows it only for a fixed list of usage and identity reads. The list is part of the code and is tested against the contract in [`cliproxy-requests.json`](../shared/test-vectors/cliproxy-requests.json). It never downloads provider tokens, reads the server configuration or runs a model request.
- **What the server may do meanwhile:** CLIProxyAPI can renew its own xAI and Antigravity tokens when it answers such a request. This was read in the source of CLIProxyAPI v8.1.37; other versions may differ.
- **What the app stores:** the address, the last result and its time, and the types and number of unsupported entries. For each account it stores the email, the provider's account id, the workspace or project id, the plan label and the names of its credential files on the server, with the time each file was last written. For an account you removed in the app, the email, these ids and the file names stay until you restore it, sign in to it directly or remove the server. The account list also contains file paths and other details; the app discards those.
- **Rejected key:** CLIProxyAPI blocks an address for 30 minutes after five failed attempts. After one rejected key the app sends nothing more until you test the connection or save a key.
- **No provider credentials:** a synced account has none on the phone. The app cannot renew its sign-in or spend its Codex reset credits.

Removing the server deletes the key, the synced accounts and the record of accounts you removed from the app. It does not change the server, and the key stays valid there. To revoke it, change the management key in CLIProxyAPI.

## Encrypted backups

In Settings, open **Backup and restore** on Android or **Encrypted backup** on iOS. These manual files work only on the platform that created them. They contain account identifiers and labels, regions and team IDs where applicable, thresholds, settings, alert rules, pins and widget layouts. They exclude credentials, cached readings and history, and also the CLIProxyAPI server, its key and the accounts synced from it.

Use a unique passphrase (12–256 UTF-8 bytes, not just whitespace). The app encrypts the file with AES-GCM using a key derived with PBKDF2-HMAC-SHA256. There is no password recovery. A backup can hold up to 256 usage accounts, 256 credit accounts and 128 layouts, with a 1 MiB limit before encryption.

Restore only a trusted file. Review the counts before confirming. Restore keeps existing accounts and sign-ins but replaces settings, alert rules, pins, matching credit labels and thresholds, and matching layouts. For added accounts, sign in again or enter the original key with the same region and team.

- **Android:** Existing accounts keep their order. Place the same widget types before restoring. Layouts apply in placement order within each type. Android controls size and position. Restore turns off lock-screen display of pinned balances.
- **iOS:** If the backup uses automatic order, its accounts come first in the stored list, in backup order. Overview still ranks them automatically. If the backup uses manual order, hidden accounts and accounts outside the backup keep their places. Restore makes room at the end for new accounts and fills the available places in backup order. In this case, if fewer than two visible accounts are restored, the device keeps its previous choice of automatic or manual order. Add widgets yourself. Restore can change which credit account appears on an existing Lock Screen widget.

## Authentication and transport

Redirect sign-in uses PKCE with S256 and random state held in memory. The callback must match the pending state before exchanging its code. Claude validates both query and embedded `code#state` forms. Codex accepts its full random state with an optional provider-added suffix.

Loopback listeners bind to `127.0.0.1` and close when the attempt ends. Claude uses port 54545, Antigravity 51121 and Codex 1455. Devin selects an ephemeral port on Android and uses the fixed port 19876 on iOS. Codex also offers device-code sign-in. Local HTTP is limited to loopback; provider traffic uses HTTPS and the platform trust store, without certificate pinning. Callback error text is HTML-escaped.

xAI discovery endpoints must use HTTPS on `x.ai` or a dot-separated subdomain. The saved token endpoint is checked again before renewal. Device polling observes expiry, denial and permanent slow-down responses, and treats HTTP 429 as a slow-down until the code expires.

## Credential lifecycle

Renewal is serialized per credential reference and re-reads the stored credential inside the lock. Removed credentials cannot be replaced by a waiting refresh. Ambiguous delivery of an authorization code or rotating refresh token ends the exchange instead of replaying it. Android permits bounded retries for connection failures known to precede transmission.

Account removal deletes local credentials before account data; reconnecting reuses the existing reference. Removal does not revoke a provider session or key. Use the provider's account settings or console to revoke access elsewhere.

Credential objects redact tokens when formatted. Logs and displayed errors use fixed messages, endpoint names or status codes rather than response bodies. Redact tokens, codes, cookies and personal identifiers before sharing diagnostics.

## Provider policy

Antigravity includes Google's installed-application client secret, a public native-client value under RFC 8252 §8.5. PKCE protects authorization; this value is not a confidential user credential. Codex's device flow receives its PKCE pair from the server rather than generating it locally.

The app uses compatibility headers required by provider endpoints. It does not imitate TLS fingerprints, solve bot challenges or substitute another application's identity to bypass restrictions. Provider permission and distribution requirements belong to the [release owner](release.md#owner-responsibilities).
