---
status: accepted
---

# Overview uses automatic or stored order, selected by one preference

On 18 November 2026 the owner chose to drop dragging (issue 88, F3). A new reading could
silently override the person's arrangement, and a fixed order could put a tight account out of sight.
The redesign shipped automatic ranking instead, without deleting the stored order or its preference.

On 26 December 2026 the owner brought back **Reorder**. One preference, `accountsManuallyOrdered`,
chooses the order for Overview (List and Dials), All accounts and its configuration preview, and
the first Claude account whose mood Settings shows. These surfaces never try to apply both orders.
A manual order can still put a tight account farther down. The header counts expired sign-ins and
**Needs attention** still finds them; neither treats low allowance as a sign-in problem.

**Automatic order** (the default, preference off). Accounts whose sign-in expired come first. Within each group the account headline
([ADR 0002](0002-one-account-headline-per-platform.md)) at the moment of presentation ranks the
account by its unrounded percentage left, lowest first. A headline the provider declares exhausted
counts as 0, even if its number is missing or positive. A headline without a figure, an account
whose reading has no windows, and an account with no reading at all come after every known figure
in their group. Ties go to the account added first, then to the account ID compared by Unicode
scalar values. The display mode never enters the order. The rank is computed when the surface is
drawn, before a filter or a widget's size trims the list, so a reset that falls due can reorder
the list without a new reading. Android does this in `inOverviewOrder` (`core/model/OverviewOrder.kt`).

**Stored order** (preference on). Reorder starts with the entire list in its current order.
Dropping an account or using Move up or Move down stores the arrangement and turns on the
preference. Done without a move changes nothing. A filter only drops rows. Readings, resets and
expired sign-ins never move a manually arranged account. Automatic order switches the preference
off without changing the stored list.

If you dragged accounts into order in 0.4.1 or earlier, that arrangement applies again after
this update. Starting with 0.5.0, Overview ignored the preference but kept both it and the
stored order. Choose **Reorder → Automatic order** to switch it off.

New accounts go last. Reconnecting keeps an account's place. When CLIProxyAPI hides an account,
it keeps its slot in the full stored list and visible accounts fill the remaining slots. Pins,
Provider scope, the iOS App Group account list and the stored-order ties in Closest resets and
Most critical use the stored order regardless of the preference. Custom keeps its own saved IDs.

Android's version 1 backup lists direct accounts in stored order but does not carry the preference
or CLIProxyAPI accounts. Restore keeps the device's choice and existing positions and appends new
accounts in archive order. The iOS backup includes the preference. Neither format changes.

Both platforms read `shared/test-vectors/overview-order.json`: the expected automatic, stored and
Custom orders for the same inputs, worked out by hand from the rule above.

## Considered options

- Sort the status icons by the same rank. Rejected by the owner: an icon that changes place with
  every reading cannot be found by position, and Android ranks separate notification groups on its
  own terms anyway ([ADR 0003](0003-status-icons-and-lock-screen-substitute.md)).
- Keep a dragged order as a second hidden override. Rejected: two sources of order on one screen.
  The one `accountsManuallyOrdered` flag makes the choice explicit; Automatic order remains one tap away.
- Rank by the account's worst window instead of its headline. Rejected: a model-scoped pool
  running dry does not block the account (ADR 0002), and the mood, the dial and the row already
  speak for the headline.
- Compare IDs with each platform's default string ordering. Rejected: Kotlin compares UTF-16 code
  units and Swift compares canonical equivalence, so the two would disagree on IDs outside the
  ASCII range. Android IDs are ASCII UUIDs; iOS IDs are the provider name and the provider's
  account ID, which can be an email address, or for a pasted key without one a digest of the
  key. The vectors hold both cases.

## Consequences

- Overview and All accounts lead with the same account at the same moment. Any other widget
  selection or the pinned icons may lead with a different one; this is intended.
- The order the app asks Android for, through each pinned account's notification `when`, is the
  stored order; pinning or unpinning changes which accounts are posted, not their order. What
  SystemUI draws is Android's decision: on API 30 the shade has listed an account whose reading
  had just changed first, against the app's `when` order (frame `05-reranked`, run
  [44586152463](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/actions/runs/44586152463)
  on `343bd88`), and listed the stored order again in the next frames.
- The status-icon device evidence no longer has a reorder step. It seeds a pre-upgrade stored
  order with the repository writer as a fixture and changes one reading so that the driver's
  Overview and All accounts projections move. It then asserts that the stored order and the
  notification `when` order the app posts stay as they were, and that the changed account's records
  carry the new reading ([Status icon device evidence](../status-icon-evidence.md)).
- On iOS, an export written before `createdAt` existed cannot rank ties by added time; the widget
  uses the export's order until the app writes the next export.
