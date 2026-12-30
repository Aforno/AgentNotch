import AgentsNotchCore
import Foundation
import SQLite3
import os
import Testing
@testable import AgentsNotch

struct HistoryPersistenceTests {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent("db-\(UUID().uuidString.prefix(8))")
    private var history: SessionHistory { SessionHistory(url: home.appendingPathComponent("sessions-v3.sqlite")) }

    private func saved(_ id: String) -> AgentSession {
        AgentSession(event: AgentEvent(
            sessionId: "claude-code:\(id)", provider: .claudeCode, hook: .userPromptSubmit, state: .thinking,
            activity: "Thinking", timestamp: Date().addingTimeInterval(-3600), task: "Original task", file: "Tracked.swift"
        ))
    }

    @Test func interruptedMigrationRetriesAndNeverReimportsClearedSessions() throws {
        let files = FileManager.default
        defer { try? files.removeItem(at: home) }
        let legacy = try #require(history.legacyURL)
        let staging = legacy.appendingPathExtension("importing")
        try history.save([]) // Schema exists, but the import never committed.
        let original = try JSONEncoder().encode([saved("old")])
        try original.write(to: legacy)
        #expect(try history.load().sessions.map(\.id) == ["claude-code:old"])
        // A cleanup error must not hide committed rows or recursively delete a directory.
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        let restored = try history.load()
        #expect(restored.notice != nil && restored.sessions.count == 1)
        try files.removeItem(at: staging)
        try history.apply(upserts: [], deletions: ["claude-code:old"])

        // Simulate interruption after COMMIT and a different writer creating a new v2 file.
        try original.write(to: staging)
        let separate = try JSONEncoder().encode([saved("other")])
        try separate.write(to: legacy)
        #expect(try history.load().sessions.isEmpty)
        #expect(!files.fileExists(atPath: staging.path))
        #expect(try Data(contentsOf: legacy) == separate)
    }

    @Test func truncatedDatabaseRestoresStagedImportBeforeNewWrites() throws {
        let files = FileManager.default
        defer { try? files.removeItem(at: home) }
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        let staging = try #require(history.legacyURL).appendingPathExtension("importing")
        try JSONEncoder().encode([saved("old")]).write(to: staging)
        try Data("SQLi".utf8).write(to: history.url)
        let restored = try history.load()
        #expect(restored.notice != nil && restored.sessions.first?.id == "claude-code:old")
        try history.apply(upserts: [saved("new")], deletions: [])
        #expect(try history.load().sessions.count == 2)
    }

    @Test @MainActor func quitDuringLoadReplaysEarlySessionEndAgainstTheSavedTimeline() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let original = saved("early")
        try history.save([original])
        let runtime = AppRuntime(socketURL: home.appendingPathComponent("test.sock"), history: history,
                                 installer: HookInstaller(home: home, bundledRelay: nil))
        let request = HookRequest(provider: "claude-code", event: "SessionEnd", answer: false,
                                  parentPID: 0, environment: [:], payload: Data(#"{"session_id":"early"}"#.utf8))
        let intake = try #require(HookMapper.intake(request, home: home))
        runtime.start()
        runtime.receive(intake)
        runtime.notifications.onOpenSession(original.id)
        runtime.stop()

        #expect(runtime.requestedSession == nil)
        let after = try #require(try history.load().sessions.first)
        #expect(after.state == .completed && after.events.count == 2)
        #expect(after.task == original.task && after.startedAt == original.startedAt && after.recentFiles == original.recentFiles)
    }

    @Test @MainActor func disablingAnswersRetiresStartupPromptsEvenIfReenabledBeforeRestore() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let enabled = OSAllocatedUnfairLock(initialState: true)
        let runtime = AppRuntime(
            socketURL: home.appendingPathComponent("test.sock"), history: history,
            installer: HookInstaller(home: home, bundledRelay: nil), answering: { enabled.withLock { $0 } }
        )
        let request = HookRequest(provider: "claude-code", event: "PermissionRequest", answer: true,
                                  parentPID: 0, environment: [:], payload: Data(#"{"session_id":"early","tool_name":"Bash"}"#.utf8))
        let intake = try #require(HookMapper.intake(request, home: home))
        try #require(intake.prompt != nil)
        runtime.start()
        defer { runtime.stop() }
        runtime.receive(intake)
        enabled.withLock { $0 = false }
        runtime.answerModeChanged()
        enabled.withLock { $0 = true }
        await runtime.waitForHistoryLoad()
        let session = try #require(runtime.store.session("claude-code:early"))
        #expect(session.pendingReplies.isEmpty && !runtime.canAnswer(session))
    }

    @Test @MainActor func failedTransactionRetriesDeletionsAndLatestEdits() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let first = saved("first"), second = saved("second")
        try history.save([first, second])
        var db: OpaquePointer?
        try #require(sqlite3_open(history.url.path, &db) == SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        let fault = "CREATE TRIGGER fail_delete BEFORE DELETE ON sessions BEGIN SELECT RAISE(ABORT, 'write failed'); END"
        try #require(sqlite3_exec(db, fault, nil, nil, nil) == SQLITE_OK)

        let store = SessionStore()
        store.restore([first, second])
        let writer = HistoryWriter(store: store, history: history, interval: .milliseconds(50))
        defer { writer.stop() }
        let (failed, failure) = AsyncStream<Bool>.makeStream()
        let (committed, success) = AsyncStream<Bool>.makeStream()
        writer.report = { message in
            if message == nil { success.yield(true) } else { failure.yield(true) }
        }
        store.onChange = { [weak writer] in writer?.schedule() }
        store.update { $0.removeAll { $0.id == first.id } }
        store.ingest(AgentEvent(sessionId: second.id, provider: .claudeCode, state: .editing, activity: "Latest edit"))
        #expect(try await next(from: failed))
        try #require(sqlite3_exec(db, "DROP TRIGGER fail_delete", nil, nil, nil) == SQLITE_OK)
        #expect(try await next(from: committed))
        let rows = try history.load().sessions
        #expect(rows.map(\.id) == [second.id] && rows.first?.activity == "Latest edit")
    }
}
