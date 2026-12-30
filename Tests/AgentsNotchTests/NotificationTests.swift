import Foundation
import Testing
@testable import AgentsNotch

struct NotificationTests {
    @Test @MainActor func launchReconcilesOldBannersWithoutRetiringNewPermissions() throws {
        let suite = "notification-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppPreferences.Key.attentionNotificationsEnabled)

        var finishLoading: Notifications.DeliveredHandler?
        var removed: [String] = []
        let notifications = Notifications(
            defaults: defaults, addRequest: { _ in }, removeDelivered: { removed += $0 },
            loadDelivered: { finishLoading = $0 }
        )
        notifications.onAnswer = { _, _, _ in Issue.record("A previous banner cannot answer a replacement request") }
        notifications.clear("early")
        notifications.clear("never-delivered")
        notifications.clear("replaced")
        let session = AgentSession(event: AgentEvent(
            sessionId: "replaced", provider: .codex, state: .waitingForUser, activity: "Needs approval",
            pendingReply: PendingReply(title: "Allow?", kind: .permission(detail: nil))
        ))
        notifications.sessionChanged(session, from: nil, waitingCount: 1, canAnswer: true)

        let oldReply = UUID()
        let restore = try #require(finishLoading)
        restore(["early": "", "late": "", "replaced": oldReply.uuidString])
        #expect(removed == ["early"])
        notifications.clear("early")
        notifications.clear("late")
        notifications.handleResponse(sessionID: "replaced", replyID: oldReply, action: Notifications.Action.allow)
        notifications.clear("replaced")
        #expect(removed == ["early", "late", "replaced"])
    }
}
