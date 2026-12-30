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

    @Test(arguments: [AgentState.completed, .failed])
    func closingTheSessionPreservesTheTurnOutcome(_ outcome: AgentState) throws {
        var stop = event("a", outcome, hook: outcome == .failed ? .stopFailure : .stop, at: 5)
        stop.activity = outcome == .failed ? "Usage limit reached" : "Tests passed"
        store.ingest(stop)
        store.ingest(event("a", .completed, hook: .sessionEnd, at: 100))
        let session = try #require(store.session("a"))
        #expect(session.state == outcome)
        #expect(session.activity == stop.activity)
        #expect(session.completedAt == stop.timestamp)
        #expect(session.updatedAt == stop.timestamp)
        #expect(session.events.first?.hook == .sessionEnd)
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

    @Test func editsKeepTheirOriginalWorkingDirectoryAndUpgradeSavedRelativePaths() throws {
        var edit = event("a", .editing, at: 1)
        edit.file = "Sources/Example.swift"
        var session = AgentSession(event: edit)
        #expect(session.recentFiles == ["Sources/Example.swift"])
        session.cwd = "/work/one"
        let history = try JSONEncoder().encode(session)
        session = try JSONDecoder().decode(AgentSession.self, from: history)
        #expect(session.recentFiles == ["/work/one/Sources/Example.swift"])
        edit.cwd = "/work/two"
        edit.file = "./Sources/Example.swift"
        session.apply(edit)
        edit.file = "/work/two/Sources/Example.swift"
        session.apply(edit)
        #expect(session.recentFiles == ["/work/two/Sources/Example.swift", "/work/one/Sources/Example.swift"])
    }

    @Test func pendingReplySurvivesConcurrentToolEvents() {
        let reply = PendingReply(title: "Allow?", kind: .permission(detail: "ls"))
        store.ingest(event("a", .waitingForUser, hook: .permissionRequest, at: 2, reply: reply))
        store.ingest(event("a", .running, hook: .postToolUse, at: 3))
        #expect(store.session("a")?.state == .waitingForUser)
        store.removePendingReply(reply.id)
        #expect(store.session("a")?.pendingReply == nil)
    }

    @Test func retiredRequestsCannotBlockAnotherTurn() {
        let reply = PendingReply(title: "Allow?", kind: .permission(detail: "ls"))
        let request = event("a", .waitingForUser, hook: .permissionRequest, at: 2, reply: reply)
        store.ingest(request)
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 3))
        #expect(store.session("a")?.totalWaitingDuration() == 1)
        store.ingest(request)
        #expect(store.session("a")?.state == .thinking)
        #expect(store.session("a")?.pendingReply == nil)
        store.ingest(event("a", .completed, hook: .stop, at: 4))
        store.ingest(event("a", .waitingForUser, hook: .permissionRequest, at: 5, reply: reply))
        #expect(store.session("a")?.state == .completed)
        #expect(store.session("a")?.pendingReply == nil)
    }

    @Test func simultaneousRequestsSurviveOpenCodeBusySignals() {
        let first = PendingReply(title: "Allow?", kind: .permission(detail: "ls"))
        let second = PendingReply(title: "Allow?", kind: .permission(detail: "pwd"))
        for reply in [first, second] {
            var request = event("a", .waitingForUser, hook: .permissionRequest, at: 2, reply: reply)
            request.provider = .openCode
            store.ingest(request)
        }
        var busy = event("a", .thinking, hook: .userPromptSubmit, at: 3)
        busy.provider = .openCode
        store.ingest(busy)
        #expect(store.session("a")?.state == .waitingForUser)
        #expect(store.session("a")?.pendingReplies == [first, second])
    }

    @Test func delayedTurnStartRetiresOnlyOlderRequestsAndRevealsNewerActivity() {
        let reply = PendingReply(title: "Allow command?", kind: .permission(detail: "ls"))
        store.ingest(event("a", .waitingForUser, hook: .permissionRequest, at: 2, reply: reply))
        store.ingest(event("a", .editing, hook: .preToolUse, at: 4))
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 3))
        #expect(store.session("a")?.pendingReply == nil)
        #expect(store.session("a")?.state == .editing)
        #expect(store.session("a")?.totalWaitingDuration() == 1)

        store.ingest(event("a", .waitingForUser, hook: .permissionRequest, at: 6, reply: reply))
        store.ingest(event("a", .thinking, hook: .userPromptSubmit, at: 5))
        #expect(store.session("a")?.pendingReply == reply)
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

    @Test func restoredActiveSessionsReconnectWithoutStaleWaits() {
        let reply = PendingReply(title: "Allow?", kind: .elicitation)
        var session = AgentSession(event: event("a", .waitingForUser, at: 1, reply: reply))
        session.apply(event("a", .running, hook: .postToolUse, at: 5))
        store.restore([session, AgentSession(event: event("b", .running, at: 3))])
        #expect(store.sessions.allSatisfy { $0.state == .unknown })
        #expect(store.attentionSessions.isEmpty)
        #expect(store.session("a")?.pendingReplies.isEmpty == true)
        #expect(store.session("a")?.waitingSince == nil)
        #expect(store.session("a")?.totalWaitingDuration() == 4)
        store.ingest(event("b", .thinking, hook: .userPromptSubmit, at: 6))
        store.completeUnknown()
        #expect(store.session("a")?.state == .completed)
        #expect(store.session("a")?.completedAt == session.updatedAt)
        #expect(store.session("b")?.state == .thinking)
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

    @Test func duplicateLaunchAndFailedHistoryRecoveryPreserveTheOriginalFile() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = SessionHistory(url: home.appendingPathComponent("sessions.sqlite"))
        let runtime = AppRuntime(socketURL: home.appendingPathComponent("test.sock"), history: history, installer: HookInstaller(home: home))
        defer { try? fm.removeItem(at: home) }
        try history.save([AgentSession(event: event("saved", .running, at: 1))])
        runtime.stop()
        #expect(try history.load().sessions.map(\.id) == ["saved"])

        let corrupt = Data("invalid sqlite".utf8)
        try corrupt.write(to: history.url)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path) }
        runtime.start()
        await runtime.waitForHistoryLoad()
        #expect(runtime.historyNotice?.contains("Saving is paused") == true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        runtime.stop()
        #expect(try Data(contentsOf: history.url) == corrupt)
    }
}
