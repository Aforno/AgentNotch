import Foundation
import Observation
import UserNotifications

/// Local notifications for sessions that need the user or failed.
@Observable
@MainActor
final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @ObservationIgnored var onOpenSession: (String) -> Void = { _ in }
    /// Unavailable outside a bundled .app (tests, `swift run`).
    private let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    override init() {
        super.init()
        center?.delegate = self
        refreshAuthorization()
    }

    func requestAuthorization() async -> Bool {
        guard let center else { return false }
        let granted = await withCheckedContinuation { continuation in
            center.requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
                continuation.resume(returning: granted && error == nil)
            }
        }
        refreshAuthorization()
        return granted
    }

    func refreshAuthorization() {
        center?.getNotificationSettings { @Sendable [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor in self?.authorization = status }
        }
    }

    /// Minimum elapsed duration before a finished top-level task triggers a completion notification.
    nonisolated static let longTaskThreshold: TimeInterval = 60

    nonisolated static func shouldNotifyCompletion(_ session: AgentSession, threshold: TimeInterval = longTaskThreshold) -> Bool {
        guard !session.isSubagent, !session.isInternalHelper, session.state == .completed else { return false }
        let endedAt = session.completedAt ?? session.updatedAt
        return endedAt.timeIntervalSince(session.startedAt) >= threshold
    }

    /// Notifies when `session` newly needs attention, failed, or finished a long task,
    /// and clears a stale notification once it no longer does.
    func sessionChanged(_ session: AgentSession, from previous: AgentState?, waitingCount: Int) {
        let defaults = UserDefaults.standard
        guard session.state != previous, !session.isInternalHelper else { return }
        let attentionOn = defaults.bool(forKey: AppPreferences.Key.attentionNotificationsEnabled)
        switch session.state {
        case .waitingForUser where attentionOn:
            deliver(session, title: waitingCount > 1 ? "\(waitingCount) agents need you" : "\(session.provider.displayName) needs you")
        // Failure and long-task completion alerts ride on attention notifications, as Settings shows.
        case .failed where attentionOn && defaults.bool(forKey: AppPreferences.Key.failureNotificationsEnabled):
            deliver(session, title: "\(session.provider.displayName) failed")
        case .completed where attentionOn && defaults.bool(forKey: AppPreferences.Key.completionNotificationsEnabled)
            && Self.shouldNotifyCompletion(session):
            deliver(session, title: "\(session.provider.displayName) finished")
        default:
            center?.removeDeliveredNotifications(withIdentifiers: [session.id])
        }
    }

    private func deliver(_ session: AgentSession, title: String) {
        let defaults = UserDefaults.standard
        // Privacy mode hides every user-derived field, including the project name.
        let isPrivate = defaults.bool(forKey: AppPreferences.Key.privacyModeEnabled)
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = isPrivate ? session.provider.displayName : session.projectName ?? session.displayTitle
        content.body = isPrivate ? session.state.displayName : session.activity
        content.userInfo = ["sessionID": session.id]
        if defaults.bool(forKey: AppPreferences.Key.attentionNotificationSoundEnabled) { content.sound = .default }
        center?.add(UNNotificationRequest(identifier: session.id, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.userInfo["sessionID"] as? String else { return }
        await MainActor.run { onOpenSession(id) }
    }
}
