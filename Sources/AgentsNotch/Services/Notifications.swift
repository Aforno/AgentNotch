import Foundation
import Observation
import UserNotifications

/// Local notifications for sessions that need the user or failed.
@Observable
@MainActor
final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    enum Category {
        static let attention = "agentnotch.attention"
        static let permission = "agentnotch.permission"
    }

    enum Action {
        static let open = "agentnotch.open"
        static let allow = "agentnotch.allow"
        static let deny = "agentnotch.deny"
    }

    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @ObservationIgnored var onOpenSession: (String) -> Void = { _ in }
    @ObservationIgnored var onAnswer: (String, ReplyDecision) -> Void = { _, _ in }
    /// Unavailable outside a bundled .app (tests, `swift run`).
    private let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    override init() {
        super.init()
        center?.delegate = self
        registerCategories()
        refreshAuthorization()
    }

    private func registerCategories() {
        let open = UNNotificationAction(identifier: Action.open, title: "Open Session", options: [.foreground])
        let allow = UNNotificationAction(identifier: Action.allow, title: "Allow")
        let deny = UNNotificationAction(identifier: Action.deny, title: "Deny", options: [.destructive])
        let attention = UNNotificationCategory(identifier: Category.attention, actions: [open], intentIdentifiers: [])
        let permission = UNNotificationCategory(identifier: Category.permission, actions: [allow, deny, open], intentIdentifiers: [])
        center?.setNotificationCategories([attention, permission])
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
    func sessionChanged(_ session: AgentSession, from previous: AgentState?, waitingCount: Int, canAnswer: Bool = false) {
        let defaults = UserDefaults.standard
        guard session.state != previous, !session.isInternalHelper else { return }
        let attentionOn = defaults.bool(forKey: AppPreferences.Key.attentionNotificationsEnabled)
        switch session.state {
        case .waitingForUser where attentionOn:
            let title = waitingCount > 1 ? "\(waitingCount) agents need you" : "\(session.provider.displayName) needs you"
            let allowsQuickReply: Bool
            if canAnswer, case .permission? = session.pendingReply?.kind { allowsQuickReply = true } else { allowsQuickReply = false }
            deliver(session, title: title, category: allowsQuickReply ? Category.permission : Category.attention)
        // Failure and long-task completion alerts ride on attention notifications, as Settings shows.
        case .failed where attentionOn && defaults.bool(forKey: AppPreferences.Key.failureNotificationsEnabled):
            deliver(session, title: "\(session.provider.displayName) failed", category: Category.attention)
        case .completed where attentionOn && defaults.bool(forKey: AppPreferences.Key.completionNotificationsEnabled)
            && Self.shouldNotifyCompletion(session):
            deliver(session, title: "\(session.provider.displayName) finished", category: Category.attention)
        default:
            center?.removeDeliveredNotifications(withIdentifiers: [session.id])
        }
    }

    private func deliver(_ session: AgentSession, title: String, category: String) {
        let defaults = UserDefaults.standard
        // Privacy mode hides every user-derived field, including the project name.
        let isPrivate = defaults.bool(forKey: AppPreferences.Key.privacyModeEnabled)
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = isPrivate ? session.provider.displayName : session.projectName ?? session.displayTitle
        content.body = isPrivate ? session.state.displayName : session.activity
        content.categoryIdentifier = isPrivate ? Category.attention : category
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
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case Action.allow: onAnswer(id, .allow)
            case Action.deny: onAnswer(id, .deny)
            default: onOpenSession(id)
            }
        }
    }
}
