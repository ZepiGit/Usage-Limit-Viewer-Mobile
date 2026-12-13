# Status icons

On Android, pin up to three accounts in total, in any mix of usage and prepaid credit accounts. Each gets a status-bar notification. Usage icons show the provider glyph and the headline figure in Left or Used mode. Credit icons show the provider mark without an amount; pull down the shade for the balance. Status icons are off by default.

iOS does not allow app icons in the status bar. Its **Pinned accounts** Lock Screen widget shows up to three usage accounts. The separate **Credits** widget shows one selected credit account.

Why it is built this way is recorded in [ADR 0003](adr/0003-status-icons-and-lock-screen-substitute.md).

## Setup on Android

1. Open Settings and find **Status bar icons**.
2. Turn on **Show status bar icons**. If notifications are not allowed, the app asks for permission on Android 13 and later while Android still offers its dialog; otherwise, and on Android 12 and earlier, where notifications are on by default but can be switched off for the app, it opens Android's notification settings for the app. Until notifications are allowed, the section says "Status bar icons cannot be shown until notifications are allowed." The **Notifications** card in Settings offers the same way back later. If you switched off only the **Status bar icons** notification category, alerts still arrive and the section says "Status bar icons cannot be shown while their notification category is turned off.", with **Open category settings** to switch it on again. If the app's Settings screen showed the block and then sees them allowed again, for example when you come back to it from Android's settings, every pinned account's icon appears at once, also one you had swiped away: allowing them again counts like turning the feature on. Otherwise the icons come back with the next sync, even if you opened the app in between; without a network connection that can take a while.
3. Under **Pinned accounts**, choose up to three accounts. To add a fourth, unpin one first. Leave **Show pinned balances on the lock screen** off unless you want others to see credit amounts and account names.

Turning the switch on or off, pinning and unpinning make the app post or remove the icons without waiting for a sync. After that the icons follow every refresh, by hand or in the background. When a reading turns stale or a reset time passes without a refresh, the app schedules a repaint for that moment; Android may run it later. Removing an account also releases its pin.

<p align="center"><img src="media/status-icons/android-16-status-bar.png" width="900" alt="Android 16 status bar, enlarged: the clock, then a Claude icon with 42, a Codex icon with 5, and the Antigravity glyph alone"></p>
<p align="center"><em>Android 16 emulator in CI, status bar enlarged four times: Claude 42, Codex 5, Antigravity at 100 (glyph alone). Synthetic accounts.</em></p>

<p align="center"><img src="media/status-icons/android-17-status-bar.png" width="900" alt="Android 17 status bar, enlarged: the clock, then a Claude icon with 42, a Codex icon with 5, and the Antigravity glyph alone"></p>
<p align="center"><em>Android 17 emulator in CI, with "Hide silent notifications in status bar" left at its default (on): Claude 42, Codex 5, Antigravity glyph alone.</em></p>

## Setup on iOS

1. In the app, open Settings → **Pinned accounts**, turn on **Show pinned accounts** and pin up to three accounts.
2. Touch and hold the Lock Screen and tap Customize. For the inline form, tap the date above the clock and choose Pinned accounts. For the rectangular or circular form, tap the widget area below the clock and add Pinned accounts there.

For a balance, choose **Settings → Lock Screen credits → Credit account**, then add **Credits** to the Lock Screen. This selection is independent of the three usage pins. See [Widgets](widgets.md#setup).

The Pinned accounts widget has no settings of its own; pins and order come from the app. With the feature off or nothing pinned, the rectangular form shows "Pin an account in Settings", the circular form a pin with "Pin in Settings", and the inline form "Pin in Settings".

## What a usage icon shows

The app decides in this order; the first that applies wins:

| You see | When |
| --- | --- |
| "!" | The last refresh failed, or the account needs signing in again. A partial result with a usable headline does not count as a failed refresh. |
| Crossed circle | The headline is exhausted, in either display mode. |
| Dash | The account has no headline yet, or its provider reports no percentage. |
| Glyph alone | The figure is exactly 100. |
| Glyph and a number, such as 42 or 5 | Any other figure, written without a leading zero. "<1" is shown as 0 and ">99" as 99. |

An underline under the number or the lone glyph means the reading is stale or its reset time has passed since it was read; the last figure stays. The other signs are never underlined.

If a provider rate-limits the app, automatic refresh for that account pauses for 15 minutes to 6 hours; if the refresh failed and you see "!", you can refresh manually to try again or wait for the pause to end.

<p align="center"><img src="media/status-icons/legend.png" width="900" alt="Every provider glyph with 42, 5, 0, 99, an underlined 42, the glyph alone, the underlined glyph alone, a crossed circle, an exclamation mark and a dash"></p>
<p align="center"><em>Every state for every provider, drawn by the app's own renderer in a unit test at xxhdpi size, not captured on a device. The last row is the disc used for a provider the app does not know.</em></p>

## Android notification rows

Pulling down the shade shows one row per account whose notification is showing. Tapping a row opens that account's detail screen.

**Credit rows** show the provider and account name, with the most critical balance first. If a refresh fails, the row can show the last known amount. An underline marks stale data, a crossed circle means exhausted, “!” means refresh failed and a dash means no usable balance.

**Usage rows:**

- **Title:** the figure with its side, such as "42% left", or the state in words: "Exhausted", "No percentage reported", "Refresh failed", "Reconnect required". When the icon is underlined, the title adds ", may be out of date". Written figures keep the full value, such as "<1% left".
- **Text below:** the window and its next reset, such as "5h limit · Resets 6:36 AM"; only the window when no reset is known, "Reset due" once it has passed, and no text when the account has no headline.
- **Header:** Android's standard header with "Usage Limits" and the provider's name ("Claude", "OpenAI Codex"). When two pinned accounts have the same provider, the account name follows it ("Claude · Claude work"). Some collapsed views hide the header.
- **Large icon:** the provider artwork you chose under Provider icons, without a text description. White marks are drawn on a dark tile.

The provider's name is in the header as text that accessibility services can read; what TalkBack actually says has not been checked.

The notifications use their own channel, **Status bar icons**, separate from usage alerts. The app creates it with default importance and no sound, vibration, light or badge, and asks Android not to alert for the group. The rows therefore sort with normal notifications rather than under "Silent".

<p align="center"><img src="media/status-icons/android-16-shade-and-lock-screen.png" width="1000" alt="Five emulator frames: the shade with three status rows; two Claude rows told apart by account name; the shade after a repository reorder written by the test driver of an earlier build; a lock screen with three account rows; a lock screen with the two Claude rows"></p>
<p align="center"><em>Android 16 emulator in CI, synthetic accounts, from historical <a href="https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44216665612">run 44216665612</a> on <code>facd42e</code>; a repository fixture from that older build. From left: the shade with three pinned accounts; two Claude accounts, told apart by name in the header; the shade after the test driver rewrote the stored order; the lock screen with three accounts; the lock screen with only the two Claude accounts pinned. The lock screen is the emulator's swipe lock without a PIN.</em></p>

## iOS Lock Screen forms

- **Rectangular:** up to three cells side by side in the app's account order, each a glyph and its content as in the table above.
- **Circular:** the first pinned account, drawn like one rectangular cell, on the accessory background.
- **Inline:** the first pinned account only. The widget hands iOS its glyph as the line's one image and its figure with the side as the text, "42% left", or a word for a state without a number ("Exhausted", "Error", "Sign-in expired", "Unknown"). An outdated figure adds "· Stale", because the inline line cannot be underlined. Apple allows one line of text and at most one image there; use the rectangular form to see all three accounts. Whether a real Lock Screen shows the glyph and the whole text has not been checked yet.

Each cell's accessibility label includes the provider and plan (where known), the full figure with its side ("42% remaining") or the state, and "Stale" for an outdated reading. When multiple pins share a provider, the label distinguishes them by account label (or masked email if no account label is available). If that identifier is missing or shared, the accessibility label includes an account number.

If the widget cannot read the app's data before the first unlock after a restart, it shows "Locked" (the circular form a lock symbol) and asks iOS to try again in 15 minutes.

<p align="center"><img src="media/status-icons/ios-pinned-accounts-views.png" width="900" alt="The Pinned accounts widget in rectangular, circular and inline sizes: three accounts with 42, an underlined 7 and the Kimi glyph alone; exhausted, error and unknown; one account; a stale first account"></p>
<p align="center"><em>View renderings at the three accessory sizes, made on macOS in CI with synthetic accounts, white on black. These are not Lock Screen screenshots: there is no wallpaper and no system tinting, and the third column is the app's inline view, not the system's inline slot.</em></p>

## Swiping an icon away

On Android 14 and later you can swipe a status notification away while the phone is unlocked. It normally comes back with the next sync, as long as the account is still pinned and notifications are allowed. Changing a setting or pinning another account does not bring it back sooner. Turning the switch off and on, or unpinning and pinning the account again, makes the app post it again without waiting for a sync. The main app also remembers when it observes notifications or the Status bar icons category blocked. When any main-app screen next observes them allowed, it restores the pinned icons from the cache, including a previously swiped icon, without another sync. The permission dialog's result uses the same observer. An ordinary return with permission unchanged does not restore a dismissed icon. If the app never observed the block, an allowed state alone is not treated as a new grant; the next sync restores the icons. An account you unpinned, or the feature switched off, while they were blocked stays that way. To get rid of an icon for good, unpin the account. On Android 13 and earlier ongoing notifications cannot be swiped away.

After the phone restarts, the icons normally return under the same conditions with the refresh that starts when you open the app, or with the next background refresh at your chosen interval if you leave it closed; Android may run it later.

This holds when a publication runs to its end. Around a crash or a permission change it is best effort:

- If the app is stopped between saving the list of accounts it means to show and posting them, the missing icons wait for the next sync.
- If that saved list is lost, a later repaint can bring back an icon you swiped away before the next sync.
- If no main-app screen observed the blocked state, allowing notifications again is not a recorded permission edge. The next sync restores the pinned icons.
- During an ordinary repaint the app checks the active summary and child immediately before updating each record. Android has no atomic “update only if still showing” operation: a swipe between that final check and the post can still race an update. The app does not claim that this gap is eliminated.

## Limits

- **Android does not promise that the icons are visible.** The status bar's width, cut-outs, other apps' icons, your notification settings and manufacturer versions of Android can each hide icons or fold them into an overflow dot. The Settings section says so: "Android decides how many icons fit. Notification settings control their visibility."
- **Why default importance.** From Android 16 r4 on, AOSP hides the status-bar icons of silent, low-importance notifications by default. On the Android 17 emulator that setting stayed on and still did not hide these icons, because their channel has default importance.
- **Lock screen.** The app marks usage rows private and asks Android to hide credit rows entirely by default. Turning on **Show pinned balances on the lock screen** marks credit rows private, so Android can still hide sensitive content. Android’s notification settings still control what appears. To keep them off the lock screen, turn off lock-screen display for the Status bar icons category where your Android version offers it; otherwise use the system setting, which applies to every app.
- **Order.** The app asks Android to show the icons in the stored account order, but Android ranks them. The stored order is the arrangement from before the app stopped offering a reorder, or the order the accounts were added in, with new accounts last. Overview's automatic order, which follows the readings, does not change the order the app asks for ([ADR 0004](adr/0004-automatic-overview-order-and-stored-order.md)). No UI can reorder existing accounts; changing which accounts are pinned leaves the stored ordering rule intact. On the tested emulators the icons followed the app's order at first post and after a repository reorder (historical, see below). On the Android 11 emulator a newly pinned account came first until the next sync. In the frame after a changed reading, the Android 11 shade also listed that account first; the following frames listed the stored order again (see below). If the app detects that the clock jumped back, or the clock does not move on within a short wait, it posts the remaining icons of that publication without the order.
- **iOS updates on WidgetKit's schedule.** The widget plans its changes ahead for the moments a reading turns stale or a reset passes, but iOS decides when it redraws, so the Lock Screen can lag the app.

## What has been checked, and where

These historical checks cover usage pins, not credit pins or their lock-screen privacy settings.

Android, historical: CI emulators with synthetic accounts, [run 44216665612](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44216665612) on `facd42e022ae6c53581a2a2ceaf53d0778e62551`, method in [Status icon device evidence](status-icon-evidence.md):

| Check | Android 11 | Android 16 | Android 17 |
| --- | --- | --- | --- |
| Three icons and three rows | Yes | Yes | Yes, with the hide-silent setting on |
| Rows' place in the shade | Under "Notifications" | Alerting section | Alerting section |
| Order at first post and after a repository reorder (historical: the reorder step was replaced, see below) | Followed | Followed | Followed |
| Newly pinned account | Came first until the next sync | In order | In order |
| Swipe away | Refused (ongoing) | Gone, returned after the sync event | Gone, returned after the sync event |
| Records with sound, vibration or light | None | None | None |
| Heads-up in the sampled frames | None | None | None |
| Lock screen (swipe lock, no PIN) | Two rows, the third icon in the overflow strip | Three rows | Icons only, no rows |

The sync here is the app's publication event fed with synthetic readings, not a real provider refresh. Tapping a row is wired in code and was not tapped in the matrix.

Since issue 88 the scenario no longer reorders accounts. It seeds a stored order that differs from the pin order and from the automatic order, then saves one synthetic reading. It asserts on the driver's projections of Overview and All accounts (not on a rendered Overview or placed widget) that they reorder. It asserts that the stored order and the pins stay as they were, that the account's summary and child notification carry the new reading, and that the notification `when` values the app stamped keep the stored order. What SystemUI then draws remains an observation in the run's report. [Run 44604950506](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44604950506) on commit `82c434c57a2461ad149f20f6293554ccda267546` made all of these checks and passed on the three emulators on its first attempt; each API's `capture-manifest.json` (artifact `status-icons-api<N>-82c434c…`) records the two title pairs under `orderSplit` (`100% left` on summary and child before, `2% left` after). Historical: [run 44586152463](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44586152463) on commit `343bd88` passed on all three emulators (Android 11 on its second attempt, after a heads-up dump the runner could not parse); that run did not yet check the notification titles. In its frame `05-reranked`, the Android 16 and 17 shades listed the three pinned accounts in the stored order. The Android 11 shade listed the account whose reading had changed first, although the app had stamped it with the oldest `when`; frames `06-states` and `07-restored` listed the stored order again. The Android 11 shade in run 44604950506's frame `05-reranked` showed the same order, the reading's account first.

iOS: the widget's views were rendered on macOS in CI, in English and German, at the three accessory sizes ([run 44210074686](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44210074686)).

Not yet checked on a phone: that it stays silent and still, that a dozing screen does not light up for a changed figure, manufacturer versions of Android, a lock screen with a PIN, what TalkBack and VoiceOver say, and on iOS the real Lock Screen (inline glyph and words, system tinting, the circular background). These are in the [release device checklist](release.md#device-checklist).
