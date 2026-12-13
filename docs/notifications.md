# Notifications

## Pinned accounts

**Android:** In **Settings → Status bar icons**, pin up to three accounts total, including prepaid balances. Allow notifications and the status-icon category. Credit rows are hidden from the lock screen by default. **Show pinned balances on the lock screen** lets Android show names and amounts, subject to system settings.

**iPhone:** Turn on **Settings → Pinned accounts → Show pinned accounts** for up to three usage accounts. Choose one credit account separately under **Lock Screen credits**, then add the [Credits widget](widgets.md#setup).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/readme/06-notifications-dark.png">
  <img src="images/readme/06-notifications-light.png" width="820" alt="Status bar icon settings and the notification shade, with pinned usage accounts next to the clock.">
</picture>

## Alerts

The app can warn you when an account drops below 20% or 10% left, when a limit is exhausted, when a reset is approaching (off by default), when a Codex reset credit becomes available or is about to expire, and when a sign-in has expired and needs reconnecting. Each type can be switched off (on iOS, all but Reset credit available), and alerts can be muted per account. The 20%, 10% and exhausted thresholds work as one ladder: when a reading reaches a new threshold, the alert names the strongest one reached if any threshold reached so far is switched on. So with only the 20% alert on, a fall from 50% to 0% still says exhausted, and 18% followed later by 8% gives the 20% alert and then the 10% one. The app asks Android to post the status notifications above silently.

**Low prepaid balance** is off by default. Set the threshold in the [credit account](credits.md). A fresh, successful reading below the threshold can trigger one alert per account. Another alert requires a recovery and a new low reading. Tapping a single balance alert opens that account on Android and the credits list on iOS. Turning alerts on does not replay a low balance already seen while alerts were off or muted.

**Quiet hours** use local time and can run overnight. Usage and low-balance thresholds crossed during quiet hours do not trigger alerts later. Ongoing problems such as an expired sign-in can still appear after quiet hours. Matching start and end times disable quiet hours. Set separate rules for usage and credit providers. An account rule overrides its provider rule, but **Allow alerts** does not override quiet hours, disabled alert types or a mute in account details.

Glyphs, Lock Screen forms and the evidence behind them are in [Status icons](status-icons.md).
