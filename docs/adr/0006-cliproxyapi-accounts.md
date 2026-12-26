# ADR 0006: Accounts synced from a CLIProxyAPI server

Status: accepted (#176)

## Context

A user can connect one CLIProxyAPI server. Its enabled accounts then appear in the app without a separate sign-in. The server names accounts by credential file, the app by the provider's account id, and the management key that reads them is an administrator key for the whole server.

## Decision

**One rule set, four vector files.** They are in `shared/test-vectors/`. The tests of both apps check the code against them:

- `cliproxy-address.json`: the address a user types or copies.
- `cliproxy-requests.json`: the only requests that may leave the app.
- `cliproxy-responses.json`: how answers and failures are read, what an account stores, and when nothing may be sent.
- `cliproxy-accounts.json`: identities, matching, hiding, signing in directly, restoring a backup, pins.

**Identity.** Claude, xAI and Antigravity accounts have an id that a read-only request through the server returns, and it equals the id a direct sign-in stores. A Claude account in two organizations has separate limits, so the organization counts too. A Codex account is its workspace plus its address: members of one workspace share `chatgpt_account_id` and have separate limits, and the direct sign-in stores no user id. Where an id is unknown, provider and address decide, unless something known contradicts it or more than one account fits. An unknown value never equals anything, and an equal workspace alone never matches. When a provider profile has no id, the app stores the address as the external id; such an address counts as an address, not as an id.

**Identities are remembered per credential.** The app keeps what the list said about a credential file and what its identity request returned, and asks again after 24 hours, when the list entry changes, or when the server has written the file again. A failed identity request therefore cannot merge or hide accounts that were identified before, as long as provider, address and workspace in their list entry are unchanged. The memory and all stored credential ids belong to one server address: saving another address clears them, because another server can use the same file names for other accounts.

**A file that was written again must be identified before its usage is read.** The time of the last write (`modtime`) changes with every token renewal, and also when another account's sign-in is stored under the same name. If the identity request then fails, the account keeps its place and its earlier readings, but no usage is read through that file. `updated_at` changes with every request and `auth_index` only with the path, so neither can show a replacement. A server that sends no `modtime` leaves such a replacement unnoticed until the identity is asked for again after 24 hours.

**A file nobody could identify changes nothing that is there.** If the identity request of a file fails and nothing is remembered for it, the file takes no part in the normal matching. It joins a direct account, a removal record or its own entry only if exactly one fits. While a visible synced entry that no other file has matched could own it as well, it joins neither the direct account nor the record and is kept back, because the next complete list would otherwise hide that entry. A file name alone is not enough to join an entry whose address or account id is known, because another account can be stored under the same name.

A file that joins nothing is kept back if it may belong to something the app knows: nothing is added for it, its usage is not read, and the entries it may belong to are not hidden until a later request succeeds. That is the case if:

- it shares an address or a file name with something known, or
- it has no address, and there is a visible synced entry, a direct account or a removal record of the same provider that no other file has matched, or
- there is a restored entry of the same provider without a sign-in that no other file has matched. If the label of that entry shows a masked address, it must fit the address of the file.

The last two cases do not apply to an entry that a known value rules out, such as another workspace. A hidden entry counts only with an equal address or file name, so that an account deleted long ago does not keep a new one away. Every other file becomes a new entry, so that an account whose profile can never be read still appears.

**Provider ids stay as they are.** A synced account carries the provider's existing id and is marked in its attributes. A new provider id would make the whole account file unreadable for older iOS builds.

**Hidden, not deleted.** An account that the server disables or drops keeps its row, readings, history, pins and mutes, and every normal account read leaves it out. Only a complete list hides accounts, and never one that a file in doubt may belong to. Removing an account in the app deletes its row and keeps a record of its identity, so that the next sync does not add it again. The record stays until the user restores the account, signs in to it directly or removes the server. Removing the server deletes the key first, then its accounts and what was remembered.

**Signing in directly takes over the entry that is there.** The row keeps its local id, history and pins and becomes direct. An exact match comes first, whatever kind of row it is. A Claude sign-in that names no organization can take over a synced entry, but not its organization, because the entry can be another organization of the same address. The organization then stays unknown until the app has read it. If no free external id can be formed, the sign-in fails instead of replacing another account. If the sign-in names no account id, the row is stored under its address and keeps the id the server gave as an attribute, so that another account with the same address stays apart. A later sign-in that names the id, or lacks it again, finds that row by id or address, unless two known ids or organizations differ. Codex is left out, because an address there can belong to several workspaces.

**The key has one way out.** One component builds every management request, from the stored address and an exact list of two routes. It never follows a redirect and never retries. The list of allowed requests is part of the code; `cliproxy-requests.json` is the contract it is tested against. The server replaces the token placeholder wherever it stands, so the app allows it only in the `Authorization` header of a relayed request. A synced account has no stored credential, so token renewal and reset-credit spending, which send an account's credential to its provider, have nothing to send and refuse such an account first. Changing the address asks for the key again. A key that was stored without its server, for example because the app ended in between, is deleted at the next refresh.

**One list request per pass, before anything else.** Every manual refresh is such a pass, also that of one account on Android. For an account signed in directly it reads no usage through the server, and the account's own reading does not wait for it. At most three upstream requests run at a time. A rejected key is stored as such and stops all requests until the user tests the connection or saves a key. A ban stops them for 30 minutes. A late failure of a request sent earlier lifts neither. A list that was read lifts both, because it proves that the server accepts the key. An outcome that the device cannot store counts in memory by the same rules. An outcome that is about the server is stored with the server and shown in Settings; it writes nothing to any account.

**Backups leave synced accounts out**, together with their pins, mutes, alert rules and widget selections. A backup account that is already there as a synced one points to that entry. An entry is given to one backup account only, first to those whose external id carries a digest. Otherwise it becomes an entry without a sign-in, which a sync takes over when the server lists the same account. If the external id names a Claude organization by its digest, that entry is matched first, so that a second entry without one gets the other organization. For Codex the match needs a second hint besides the workspace: the digest in the external id or the masked address in the label. If another member of the workspace already holds the plain workspace id, a backup account whose masked address contradicts that member is left out, and the result page says so. A new entry would need the same external id, and taking the existing one would give its pins and rules to another person.

## Consequences

- The organization of a directly signed-in Claude account can be missing. The account id and the address are always stored when the profile gives them, the organization only once the app has read it. As soon as the server lists that account id with an organization, the app reads the profile with the direct sign-in, straight from Anthropic, and stores the organization. A single listed organization is enough, because it can be another one than that of the direct account. The read is repeated in the next pass only if it failed or named no organization. Until then a single listed organization counts as the direct account. If there are two, the app cannot tell which of them it is. Organizations that already have an entry keep it, the others are not added, and Settings shows them as already connected until a later read succeeds or the user signs in again.
- Two members of one Codex workspace who both sign in directly are two accounts.
- A direct Codex account has no stored user id. A sign-in to the same workspace with another address therefore counts as another member and becomes a second entry, also when the same person changed the address. Replacing the first entry instead would merge two members.
- A backup names the organization of a Claude account only if the external id carries its digest. A backup account with the plain id is therefore restored into a synced entry of the same Claude account, even if that entry is another organization, unless another account of the backup names that organization.
- A restored Codex account with a custom label and no digest is not matched by a sync. The user signs in to it or removes it.
- If the server always returns an entry the app cannot read, no account is ever hidden. Settings says so.
