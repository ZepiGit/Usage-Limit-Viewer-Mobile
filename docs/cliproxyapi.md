# CLIProxyAPI

If you run a [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) server, Usage Limits can show the limits of the accounts on it. You enter the server once; there is nothing to select.

## Connect

You need:

- a CLIProxyAPI version with the v8 management API,
- an address the phone reaches over HTTPS with a valid certificate, and
- the management key, with remote management turned on in CLIProxyAPI.

On Overview, tap **Sync CLIProxyAPI** below **Add account**, or open **Settings → CLIProxyAPI**. Enter the address and the key, and connect. You can paste the address from the browser, for example `https://proxy.example.com/management.html#/`. A plain `http://` address is refused, also on a home network.

The key gives full control of the server. Read [what the app does with it](security.md#cliproxyapi-server) first.

## What appears

Every enabled Claude, Codex, Grok and Antigravity account. Other types and API keys are listed in Settings as not supported.

| On the server | In the app |
| :--- | :--- |
| Account added or enabled | It appears with the next refresh |
| Account disabled or deleted | It disappears from Overview, widgets, status icons and alerts |
| Account enabled again | It returns with its history and pins |
| Account needs a new sign-in | It stays visible and asks you to sign in again in CLIProxyAPI |
| Several files for one account | One entry |
| Server cannot be reached, or an error | Nothing appears or disappears |
| A file cannot be identified yet | Existing accounts stay. If it may belong to an account you have or removed, no new entry appears until it is clear |

An account you have also signed in to in the app stays as it is, and Settings shows it as already connected. If you sign in directly to an account that came from the server, it stays one entry with its history and pins, and from then on the app reads it directly.

Accounts with the same email stay separate when their provider ids or workspaces differ, for example a personal and a team workspace.

## Remove

- **One account:** remove it as usual. It stays away until you restore it under **Settings → CLIProxyAPI** or sign in to it directly in the app. While the app may not send anything to the server, a restored account comes back with the next successful sync.
- **An account you signed in to directly:** if the server still lists it as enabled, it comes back as an account of the server with the next refresh. Remove it once more to keep it away.
- **The server:** this deletes the key, all accounts that came from it and the record of accounts you removed. If you connect the server again, those accounts appear again. Nothing changes on the server.

Backups leave out the server and its accounts. Connect it again after restoring.

## If it does not work

| Message | What to check |
| :--- | :--- |
| Management key rejected | Enter the key again. The app sends nothing more until you save a key or test the connection |
| The stored key could not be read | Enter the key again. This can happen when the phone loses its encryption key |
| The key contains characters that are not allowed | Copy the key again. An invisible space may have been copied with it |
| Address blocked for a while | CLIProxyAPI blocks an address for 30 minutes after five failed attempts |
| Remote management not available | Turn on remote management in CLIProxyAPI and set a key |
| No management API found | Check the address and the CLIProxyAPI version |
| Address redirects | Enter the address it ends up at |
| This device could not store its accounts | Free some storage and refresh. The accounts you see stay as they are |
| No Google project for an account yet | Use the Antigravity account in CLIProxyAPI once, then refresh |
| Part of the list could not be read | The app keeps every account until the list is complete again |

Reset credits of a synced Codex account are shown, but can only be used after signing in to it directly.
