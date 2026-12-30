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
    @ObservationIgnored var onAnswer: (String, UUID, ReplyDecision) -> Void = { _, _, _ in }
    /// Unavailable outside a bundled .app (tests, `swift run`).
    private let center: UNUserNotificationCenter?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let addNotificationRequest: (UNNotificationRequest) -> Void
    @ObservationIgnored private let removeDeliveredNotifications: ([String]) -> Void
    /// Session IDs with a notification delivered during this process lifetime,
    /// avoiding redundant XPC `removeDeliveredNotifications` calls on every tool event.
    @ObservationIgnored private(set) var deliveredSessionIDs: Set<String> = []

    override convenience init() {
        let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
        self.init(
            center: center,
            defaults: .standard,
            addRequest: { center?.add($0) },
            removeDelivered: { center?.removeDeliveredNotifications(withIdentifiers: $0) }
        )
    }

    init(
        center: UNUserNotificationCenter? = nil,
        defaults: UserDefaults = .standard,
        addRequest: @escaping (UNNotificationRequest) -> Void,
        removeDelivered: @escaping ([String]) -> Void
    ) {
        self.center = center
        self.defaults = defaults
        self.addNotificationRequest = addRequest
        self.removeDeliveredNotifications = removeDelivered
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
        return endedAt.timeIntervalSince(session.turnStartedAt ?? session.startedAt) >= threshold
    }

    func clear(_ sessionID: String) {
        guard deliveredSessionIDs.remove(sessionID) != nil else { return }
        removeDeliveredNotifications([sessionID])
    }

    /// Notifies when `session` newly needs attention, failed, or finished a long task,
    /// and clears a stale notification once it no longer does.
    func sessionChanged(_ session: AgentSession, from previous: AgentSession?, waitingCount: Int, canAnswer: Bool) {
        guard !session.isInternalHelper,
              session.state != previous?.state || session.pendingReply?.id != previous?.pendingReply?.id else { return }
        let attentionOn = defaults.bool(forKey: AppPreferences.Key.attentionNotificationsEnabled)
        switch session.state {
        case .waitingForUser where attentionOn:
            let title = waitingCount > 1 ? "\(waitingCount) agents need you" : "\(session.provider.displayName) needs you"
            deliver(session, title: title, permissionID: canAnswer ? session.permissionReplyID : nil)
        // Failure and long-task completion alerts ride on attention notifications, as Settings shows.
        case .failed where attentionOn && defaults.bool(forKey: AppPreferences.Key.failureNotificationsEnabled):
            deliver(session, title: "\(session.provider.displayName) failed")
        case .completed where attentionOn && defaults.bool(forKey: AppPreferences.Key.completionNotificationsEnabled)
            && Self.shouldNotifyCompletion(session):
            deliver(session, title: "\(session.provider.displayName) finished")
        default:
            clear(session.id)
        }
    }

    private func deliver(_ session: AgentSession, title: String, permissionID: UUID? = nil) {
        // Privacy mode hides every user-derived field, including the project name.
        let isPrivate = defaults.bool(forKey: AppPreferences.Key.privacyModeEnabled)
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = isPrivate ? session.provider.displayName : session.projectName ?? session.displayTitle
        content.body = isPrivate ? session.state.displayName : session.pendingReply?.title ?? session.activity
        content.categoryIdentifier = Category.attention
        content.userInfo = ["sessionID": session.id]
        if !isPrivate, let permissionID {
            content.categoryIdentifier = Category.permission
            content.userInfo["replyID"] = permissionID.uuidString
        }
        if defaults.bool(forKey: AppPreferences.Key.attentionNotificationSoundEnabled) { content.sound = .default }
        deliveredSessionIDs.insert(session.id)
        addNotificationRequest(UNNotificationRequest(identifier: session.id, content: content, trigger: nil))
    }

    func handleResponse(sessionID: String, replyID: UUID?, action: String) {
        deliveredSessionIDs.remove(sessionID)
        switch action {
        case Action.allow, Action.deny:
            guard let replyID else { return }
            onAnswer(sessionID, replyID, action == Action.allow ? .allow : .deny)
        case Action.open, UNNotificationDefaultActionIdentifier:
            onOpenSession(sessionID)
        default:
            break
        }
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let id = info["sessionID"] as? String else { return }
        let replyID = (info["replyID"] as? String).flatMap(UUID.init(uuidString:))
        let action = response.actionIdentifier
        await MainActor.run {
            handleResponse(sessionID: id, replyID: replyID, action: action)
        }
    }
}

extension AgentSession {
    /// An old banner must never act on a different permission or another kind of prompt.
    var permissionReplyID: UUID? {
        guard state == .waitingForUser, case .permission? = pendingReply?.kind else { return nil }
        return pendingReply?.id
    }
}
