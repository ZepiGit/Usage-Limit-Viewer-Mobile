# Widgets

Widgets in [Usage Limits Mobile](../README.md) show the app's cached readings. They never hold credentials or contact providers. Add accounts in the app first, then pick what to display. Phones, tablets and widget families: [Devices](DEVICES.md).

## Catalog

Real Android widget renders, light and dark, in every type and size.

### Account Rings

A ring per account with the provider mark, name and reset.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/widgets/account-rings-dark.png">
  <img src="images/widgets/account-rings-light.png" width="880" alt="Account Rings widget in 4×3, 4×2 and 2×2.">
</picture>

### Mini Rings

Compact rings with logos; capacity depends on the size.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/widgets/mini-rings-dark.png">
  <img src="images/widgets/mini-rings-light.png" width="880" alt="Mini Rings widget in 4×1, 2×2 and 1×2.">
</picture>

### Usage Bars

Account cards with a bar and reset time per limit.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/widgets/usage-bars-dark.png">
  <img src="images/widgets/usage-bars-light.png" width="880" alt="Usage Bars widget in 4×4, 4×2 and 2×2.">
</picture>

### Usage Summary

One leading account with its limits and next reset (Android). It is one row tall and resizes only sideways. Android 12 and later place it at 4×1 where the launcher supports target sizes; otherwise the launcher sizes it from a 180 dp minimum width, so its width in cells depends on the grid. The two-row frames are renders, not heights a launcher offers.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/widgets/usage-summary-dark.png">
  <img src="images/widgets/usage-summary-light.png" width="880" alt="Usage Summary widget rendered in 4×2, 4×1 and 2×2 frames; on a home screen it is one cell tall.">
</picture>

### Credits

Home Screen prepaid balances, worst status first: up to one, three or six accounts depending on size. Credits always uses the dark widget panel, so the light and dark boards match. The smallest Android tile has a 110 × 110 dp minimum.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/widgets/credits-dark.png">
  <img src="images/widgets/credits-light.png" width="880" alt="Credits widget in 4×4, 4×2 and 2×2 on the dark widget panel.">
</picture>

### iOS widgets

| Widget | iOS | Forms |
| :--- | :--- | :--- |
| Usage Bars, Account Rings, Mini Rings | 17+ | Configurable: choose an account, a service or your own selection |
| Usage Limits, Usage Limits (Clear) | 16+ | Small, medium, large and rectangular Lock Screen |
| Usage Ring | 16+ | Small and circular Lock Screen |
| Credits | 16+ | Small, medium and large on the Home Screen; one selected account in rectangular, circular and inline Lock Screen forms |
| Pinned accounts | 16+ | Rectangular, circular and inline Lock Screen |

<picture>
  <img src="media/status-icons/ios-pinned-accounts-views.png" width="880" alt="The three Lock Screen forms of the Pinned accounts widget on iPhone.">
</picture>

## Setup

**Android.** Open the launcher's widget picker, choose Usage Limits, place a widget and resize it. At placement choose Closest resets (the default), Most critical, All accounts, One account, One provider or a Custom list. Each usage widget has its own background colour, opacity and text tone, and follows the app's icon choices. The Credits Home Screen widget has no account selection. [Status bar icons](status-icons.md) have a separate limit of three pins shared by usage and credit accounts.

**All accounts** follows Overview, including in the configuration preview. By default expired sign-ins come first, then accounts with less allowance left. Choose **Reorder** on Overview to arrange the accounts yourself. New ones go last. Choose **Reorder → Automatic order** to follow the readings again. A Custom list keeps its own order.

**iOS.** Add Usage Limits from the Home Screen gallery. Configurable widgets need iOS 17; edit a custom layout's accounts and order in app Settings.

**iOS Lock Screen.** Choose **Settings → Lock Screen credits → Credit account** in the app, then add **Credits** to the Lock Screen. Anyone who can see it may see the name and balance. Choose **Off** to clear the selection. If the account is unavailable, choose another; the widget does not substitute a different balance. This choice changes neither the Home Screen ranking nor the three usage pins in [Pinned accounts](status-icons.md#setup-on-ios).

Widgets keep their own look when the app's theme or fonts change. Account links open that account’s details. The iOS Home Screen Usage Ring opens Overview.

## Percentages: left or used

**Settings → Display → Show percentages as** switches between **Left** (the default) and **Used** for Overview, account detail, Resets, notification texts and every usage widget; on Android the Overview chip does the same. Fills follow the displayed figure, while severity, ordering and alert thresholds always follow what is left. Credits are money and are not affected. On a German device: **Einstellungen → Anzeige → Prozente anzeigen als**, **Übrig/Verbraucht**.

## Refresh

Widgets update when the app refreshes, when you sign in, remove or reset an account, and on the system's own schedule. Choose a background sync interval of 5, 15, 30, 60 or 180 minutes (30 by default); the system decides when to run it. Check **Settings → Diagnostics → Refresh by account** on Android or **Settings → Refresh by account** on iOS for the last successful reading, failed or partial attempts, the next estimated refresh and any rate-limit pause. An elapsed reset reads "Reset due" until the next fetch. The full behaviour reference is in the [architecture notes](architecture.md#widget-behaviour-reference).
