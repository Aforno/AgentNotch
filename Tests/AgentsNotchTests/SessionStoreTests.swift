import Foundation
import Observation
import Testing
@testable import AgentsNotch

private func event(
    _ id: String, _ state: AgentState, hook: HookEventName? = nil, at seconds: TimeInterval,
    parent: String? = nil, reply: PendingReply? = nil
) -> AgentEvent {
    AgentEvent(sessionId: id, provider: .claudeCode, hook: hook, state: state, activity: state.displayName,
               timestamp: Date(timeIntervalSince1970: seconds), parentSessionId: parent, pendingReply: reply)
}

@MainActor
struct SessionStoreTests {
    let store = SessionStore()

    @Test func groupsReflectSettledDescendantsBeforeNotifyingReaders() {
        let reply = PendingReply(title: "Allow?", kind: .permission(detail: "ls"))
        store.ingest(event("leaf", .waitingForUser, at: 1, parent: "child", reply: reply))
        store.ingest(event("child", .running, at: 2, parent: "root"))
        #expect(store.groups.map(\.id) == ["child"])
        var group: SessionGroup?
        store.onChange = { [weak store] in group = store?.group(containing: "leaf") }
        store.ingest(event("root", .failed, at: 3))
        #expect(group?.members.map(\.id) == ["root", "child", "leaf"])
        #expect(group?.members.allSatisfy { $0.state == .failed && $0.pendingReply == nil } == true)
        store.prune(completedBefore: Date(timeIntervalSince1970: 4))
        #expect(store.groups.isEmpty)
    }

    @Test func readingGroupsAfterAnEarlierReaderStillTracksChanges() async {
        store.ingest(event("a", .running, at: 1))
        #expect(store.userGroups.map(\.id) == ["a"])
        await confirmation("Observed a change to the group") { changed in
            _ = withObservationTracking { store.userGroups } onChange: { changed() }
            store.ingest(event("a", .editing, at: 2))
        }
        #expect(store.userGroups.first?.root.state == .editing)
    }

    @Test func turnRunsToCompletion() {
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 1))
        store.ingest(event("a", .executingTool, hook: .preToolUse, at: 2))
        store.ingest(event("a", .completed, hook: .stop, at: 3))
        #expect(store.session("a")?.state == .completed)
        #expect(store.session("a")?.completedAt == Date(timeIntervalSince1970: 3))
    }

    @Test func completionFromAnOlderTurnIsIgnored() {
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 10))
        store.ingest(event("a", .completed, hook: .stop, at: 5))
        #expect(store.session("a")?.state == .thinking)
    }

    @Test func onlyANewTurnReopensAFinishedSession() {
        store.ingest(event("a", .completed, hook: .stop, at: 1))
        store.ingest(event("a", .executingTool, hook: .preToolUse, at: 2))
        #expect(store.session("a")?.state == .completed)
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 3))
        #expect(store.session("a")?.state == .thinking)
    }

    @Test func delayedStartDoesNotRewindProgress() {
        store.ingest(event("a", .executingTool, hook: .preToolUse, at: 2))
        store.ingest(event("a", .starting, hook: .sessionStart, at: 3))
        #expect(store.session("a")?.state == .executingTool)
    }

    @Test func pendingReplySurvivesConcurrentToolEvents() {
        let reply = PendingReply(title: "Allow?", kind: .permission(detail: "ls"))
        store.ingest(event("a", .waitingForUser, hook: .permissionRequest, at: 2, reply: reply))
        store.ingest(event("a", .running, hook: .postToolUse, at: 3))
        #expect(store.session("a")?.state == .waitingForUser)
        store.removePendingReply(reply.id)
        #expect(store.session("a")?.pendingReply == nil)
    }

    @Test func sessionEndForAnUnseenSessionIsDropped() {
        #expect(!store.ingest(event("ghost", .completed, hook: .sessionEnd, at: 1)))
        #expect(store.sessions.isEmpty)
    }

    @Test func childrenSettleWhenTheirParentFinishes() {
        store.ingest(event("parent", .running, at: 1))
        store.ingest(event("child", .executingTool, at: 2, parent: "parent"))
        store.ingest(event("parent", .failed, hook: .stop, at: 3))
        #expect(store.session("child")?.state == .failed)
        #expect(store.groups.map(\.members.count) == [2])
    }

    @Test func groupsPutAttentionFirst() {
        store.ingest(event("done", .completed, at: 3))
        store.ingest(event("busy", .running, at: 2))
        store.ingest(event("ask", .waitingForUser, at: 1))
        #expect(store.groups.map(\.id) == ["ask", "busy", "done"])
        #expect(store.attentionSessions.map(\.id) == ["ask"])
    }

    @Test func restoreClearsRepliesAndMarksActiveSessionsUnverified() {
        var session = AgentSession(event: event("a", .running, at: 1))
        session.pendingReplies = [PendingReply(title: "Allow?", kind: .elicitation)]
        store.restore([session])
        #expect(store.session("a")?.state == .unknown)
        #expect(store.session("a")?.pendingReplies.isEmpty == true)
        store.completeUnknown()
        #expect(store.session("a")?.state == .completed)
    }

    @Test func pruneKeepsActiveAndRecentSessions() {
        store.ingest(event("old", .completed, at: 1))
        store.ingest(event("new", .completed, at: 100))
        store.ingest(event("live", .running, at: 1))
        store.prune(completedBefore: Date(timeIntervalSince1970: 50))
        #expect(Set(store.sessions.map(\.id)) == ["new", "live"])
        #expect(SessionHistory.retention(days: 0) == nil)
        #expect(SessionHistory.retention(days: 30) == TimeInterval(30 * 86_400))
    }

    @Test func waitingDurationAccumulatesAcrossWaitIntervals() {
        store.ingest(event("w", .thinking, hook: .userPromptSubmit, at: 10))
        store.ingest(event("w", .waitingForUser, hook: .permissionRequest, at: 20))
        store.ingest(event("w", .running, hook: .postToolUse, at: 35))
        store.ingest(event("w", .waitingForUser, hook: .permissionRequest, at: 40))
        store.ingest(event("w", .completed, hook: .stop, at: 50))
        let session = store.session("w")
        #expect(session?.totalDuration() == 40)
        #expect(session?.totalWaitingDuration() == 25)
    }

    @Test func duplicateLaunchAndFailedHistoryRecoveryPreserveTheOriginalFile() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = SessionHistory(url: home.appendingPathComponent("sessions.json"))
        let runtime = AppRuntime(socketURL: home.appendingPathComponent("test.sock"), history: history, installer: HookInstaller(home: home))
        defer { try? fm.removeItem(at: home) }
        try history.save([AgentSession(event: event("saved", .running, at: 1))])
        runtime.stop()
        #expect(try history.load().sessions.map(\.id) == ["saved"])

        let corrupt = Data("invalid json".utf8)
        try corrupt.write(to: history.url)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path) }
        runtime.start()
        #expect(runtime.historyNotice?.contains("Saving is paused") == true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        runtime.stop()
        #expect(try Data(contentsOf: history.url) == corrupt)
    }
}
