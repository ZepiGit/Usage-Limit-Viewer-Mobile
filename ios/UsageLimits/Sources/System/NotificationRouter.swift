import Foundation
import UserNotifications

/// Keeps the most recent tap until the app installs its handler, including on cold launch.
@MainActor
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {

    static let shared = NotificationRouter()

    enum Destination: Sendable {
        case account(String)
        case credits
    }

    var onTap: ((Destination) -> Void)? {
        didSet {
            guard let onTap, let pending else { return }
            self.pending = nil
            onTap(pending)
        }
    }

    private var pending: Destination?

    private func route(_ destination: Destination) {
        if let onTap {
            onTap(destination)
        } else {
            pending = destination
        }
    }

    private override init() { super.init() }

    /// Installs this as the notification delegate.
    ///
    /// Must happen before launch finishes, or the system delivers the launch tap to nobody and
    /// the first notification a user acts on is the one that does not route.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// The `async` form of the delegate method, not the completion-handler one.
    ///
    /// Under Swift 6 strict concurrency the completion-handler form cannot be written from a
    /// main-actor class: the handler is not `Sendable`, so hopping to the main actor to read
    /// `onTap` and then calling it is "sending 'completionHandler' risks causing data races".
    /// Only the destination crosses the isolation boundary; `response` never escapes.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let destination: Destination
        if let id = info["creditAccountId"] as? String, !id.isEmpty {
            destination = .credits
        } else if let id = info["accountId"] as? String, !id.isEmpty {
            destination = .account(id)
        } else {
            return
        }
        await MainActor.run { NotificationRouter.shared.route(destination) }
    }

    /// Shows an alert that arrives while the app is in the foreground.
    ///
    /// Without this method the system suppresses foreground presentation entirely, and the
    /// scheduler posts from the foreground on purpose — a user who opens the app and pulls to
    /// refresh is meant to hear about a limit that just ran out. The sound the scheduler sets
    /// was inaudible for the same reason.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
