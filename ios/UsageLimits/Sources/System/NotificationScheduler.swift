import Foundation
import UserNotifications
import UsageLimitsKit

/// Posts the alerts the kit has already decided on.
///
/// Deliberately thin. Every judgement — what counts as an edge, which tier speaks, what has
/// already been said — belongs to `NotificationEvaluator` and `NotificationLedger`, which run on
/// Linux and are tested there. This type knows only how to ask permission and how to hand a
/// string to the system, so the logic that decides whether a user hears anything is never in a
/// file that can only be exercised on a device.
@MainActor
enum NotificationScheduler {

    private static let categoryIdentifier = "com.usagelimits.quota"

    /// Asks once, and reports whether alerts may be posted at all.
    ///
    /// `.alert` and `.sound` only: this app has nothing to badge. A badge count on a quota
    /// monitor would be a number with no meaning — quota is a level, not a queue.
    static func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            // A refusal and a failure to ask are the same thing from here: nothing can be
            // posted, and the app carries on showing the numbers on screen, which is its actual
            // job.
            return false
        }
    }

    /// Shows what the container has decided, and takes back what is shown about hidden and deleted
    /// accounts of a CLIProxyAPI server.
    static func deliver(from container: UsageLimitsContainer) async throws {
        try await container.deliverNotifications(
            texts: LocalizedNotificationTexts(),
            post: { await post($0) },
            withdraw: { await withdraw(accountIDs: $0) })
    }

    /// Removes the delivered notifications of these accounts. One without them stays as it is.
    private static func withdraw(accountIDs: Set<String>) async {
        let centre = UNUserNotificationCenter.current()
        // Not the async form: its result is not `Sendable`. The handler runs on a queue of the
        // system, so it must not take over the isolation of this type.
        let identifiers = await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            centre.getDeliveredNotifications { @Sendable notifications in
                continuation.resume(returning: notifications.map(\.request).filter { request in
                    guard let id = request.content.userInfo["accountId"] as? String else { return false }
                    return accountIDs.contains(id)
                }.map(\.identifier))
            }
        }
        if !identifiers.isEmpty { centre.removeDeliveredNotifications(withIdentifiers: identifiers) }
    }

    /// Posts one notification per event.
    ///
    /// The caller has already claimed these, so posting is unconditional — no deduplication
    /// happens here, and none should: a second opinion about whether something has been said
    /// already is exactly how a duplicate or a silence gets introduced.
    ///
    /// Each request carries the event's own key as its identifier. Re-posting the same key
    /// replaces rather than stacks, so even a bug upstream cannot produce two copies of one
    /// alert sitting in Notification Centre. A standing finding keeps its key while it holds
    /// (one per account and finding), so when the ledger hands it back reworded — three reset
    /// credits instead of two — the new sentence replaces the old one.
    ///
    /// Returns the events the system refused, `notificationsNotAllowed` while notifications are
    /// off among them, so the container can offer a refused standing finding again.
    private static func post(_ events: [NotificationEvaluator.Event]) async -> [NotificationEvaluator.Event] {
        let centre = UNUserNotificationCenter.current()
        var refused: [NotificationEvaluator.Event] = []
        for event in events {
            let content = UNMutableNotificationContent()
            content.title = "Usage Limits"
            content.body = event.line
            // A standing finding restates a condition, so it arrives without sound; an edge,
            // something that just changed, keeps it. One notification per event, so this is
            // Android's rule (silent unless the post carries an alert) applied per post.
            content.sound = event.isStanding ? nil : .default
            content.categoryIdentifier = categoryIdentifier
            // A balance has no quota detail. Keep its id out of the usage-account router.
            if let creditID = event.creditAccountID {
                content.userInfo = ["creditAccountId": creditID]
            } else {
                content.userInfo = ["accountId": event.accountId]
            }

            // No trigger: delivered immediately. These describe something that has already
            // happened, and a quota alert scheduled for later is a quota alert about the past.
            do {
                try await centre.add(
                    UNNotificationRequest(identifier: event.key, content: content, trigger: nil))
            } catch {
                refused.append(event)
            }
        }
        return refused
    }
}
