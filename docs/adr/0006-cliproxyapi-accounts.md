# ADR 0006: Accounts synced from a CLIProxyAPI server

Status: accepted (#176)

## Context

A user can connect one CLIProxyAPI server. Its enabled accounts then appear in the app without a separate sign-in. The server names accounts by credential file, the app by the provider's account id, and the management key that reads them is an administrator key for the whole server.

## Decision

**One rule set, four vector files.** Both apps read them from `shared/test-vectors/`:

- `cliproxy-address.json`: the address a user types or copies.
- `cliproxy-requests.json`: the only requests that may leave the app.
- `cliproxy-responses.json`: how answers and failures are read, and when nothing may be sent.
- `cliproxy-accounts.json`: matching, hiding, signing in directly, pins.

**Identity.** Claude, xAI and Antigravity accounts have an id that a read-only request through the server returns, and it equals the id a direct sign-in stores. Codex members of one workspace share `chatgpt_account_id` and have separate limits, so a Codex account is its workspace plus its address. A Claude account in two organizations has separate limits, so the organization counts too. Where an id is unknown, provider and address decide, unless something known contradicts it or more than one account fits.

**Provider ids stay as they are.** A synced account carries the provider's existing id and is marked in its attributes. A new provider id would make the whole account file unreadable for older iOS builds.

**Hidden, not deleted.** An account that the server disables or drops keeps its row, readings, history, pins and mutes, and every normal account read leaves it out. Only a complete list hides accounts. Removing an account in the app deletes its row and remembers its identity, so that the next sync does not add it again. Removing the server deletes the key first, then its accounts and what was remembered.

**The key has one way out.** One component builds every management request, from the stored address and the fixed list. It never follows a redirect and never retries. A synced account has no stored credential, so token renewal and reset-credit spending, which send an account's credential to its provider, have nothing to send and refuse such an account first. Changing the address asks for the key again.

**One list request per pass, before anything else.** At most three upstream requests run at a time. A rejected key is stored as such and stops all requests until the user tests the connection or saves a key.

**Backups leave synced accounts out**, together with their pins, mutes, alert rules and widget selections. A restored account that has no sign-in yet is taken over when the server lists the same account.

## Consequences

- A Claude account signed in directly before this change has no stored organization. If the server lists that account in two organizations, both appear beside the direct one until it is reconnected.
- Two members of one Codex workspace who both sign in directly now stay two accounts. Before, the second replaced the first.
- If the server always returns an entry the app cannot read, no account is ever hidden. Settings says so.
