import AgentsNotchCore
import Foundation
import Observation
import os
import SQLite3
import Testing
@testable import AgentsNotch

private func makeEvent(
    _ id: String, _ state: AgentState, provider: AgentProvider = .claudeCode, hook: HookEventName? = nil,
    at seconds: TimeInterval = 1, parent: String? = nil, activity: String? = nil, reply: PendingReply? = nil,
    origin: AgentOrigin? = nil, cwd: String? = nil, task: String? = nil
) -> AgentEvent {
    AgentEvent(
        sessionId: id, provider: provider, hook: hook, state: state, activity: activity ?? state.displayName,
        timestamp: Date(timeIntervalSince1970: seconds), task: task, cwd: cwd, origin: origin,
        parentSessionId: parent, pendingReply: reply
    )
}

struct StoreRuntimePerformanceTests {
    @Test func taskTitleStripsImageMarkersAndFiltersMarkup() {
        #expect(TaskTitle.displayable("[Image #1] Fix auth flow [Image #23]") == "Fix auth flow")
        #expect(TaskTitle.displayable("<system-reminder>") == nil)
        #expect(TaskTitle.displayable("</user_query>") == nil)
        #expect(TaskTitle.displayable("You are a helpful assistant") == nil)
        #expect(TaskTitle.displayable(TaskTitle.untitled) == nil)
    }

    @Test func projectIdentityCachesWorktreeResolutionAcrossRepeatedCalls() throws {
        ProjectIdentity.clearCache()
        let checkout = try LinkedGitWorktree.make()
        defer { try? FileManager.default.removeItem(at: checkout.root); ProjectIdentity.clearCache() }
        #expect(ProjectIdentity.name(of: checkout.worktree.path) == checkout.repositoryName)
        // Remove `.git` file to prove subsequent lookups hit the in-memory cache rather than disk.
        try FileManager.default.removeItem(at: checkout.worktree.appendingPathComponent(".git"))
        #expect(ProjectIdentity.name(of: checkout.worktree.path) == checkout.repositoryName)
        ProjectIdentity.clearCache()
        #expect(ProjectIdentity.name(of: checkout.worktree.path) == checkout.worktree.lastPathComponent)
    }

    @Test func agentSessionSlimsRecordedAndDecodedEventsAndMaintainsCaches() throws {
        let largePlan = AgentPlan(title: "Big rollout", steps: [AgentStep(id: "1", title: "Deploy service", status: .inProgress)],
                                  updatedAt: Date(timeIntervalSince1970: 2))
        let fatReply = PendingReply(title: "Approve plan", kind: .plan(String(repeating: "x", count: 4096)))
        let fatOrigin = AgentOrigin(bundleIdentifier: "com.apple.Terminal", processIdentifier: 4242, terminalProgram: "Apple_Terminal",
                                    terminalSessionIdentifier: "tab-1", tmuxPane: "%9", tmuxSocket: "/tmp/tmux", tty: "/dev/ttys001")
        var ev = makeEvent("claude-code:slim", .waitingForUser, hook: .preToolUse, at: 2, activity: "Approving plan",
                           reply: fatReply, origin: fatOrigin, cwd: "/tmp/repo", task: "[Image #2] Ship feature")
        ev.tool = "ExitPlanMode"; ev.toolCallID = "call-9"; ev.promptId = "prompt-4"; ev.plan = largePlan
        ev.workflow = WorkflowUpdate(id: "wf-1", title: "Release", status: .running, steps: nil)
        ev.applicationURL = URL(string: "https://claude.ai/chat/slim")

        var session = AgentSession(event: ev)
        #expect(session.origin == fatOrigin && session.plan == largePlan && session.pendingReply == fatReply)
        #expect(session.displayTitle == "Ship feature")
        #expect(ActivityQuery.matchesSearch(session, needle: "Deploy service"))
        #expect(ActivityQuery.matchesSearch(session, needle: "Release"))

        let recorded = try #require(session.events.first)
        #expect(recorded.origin == nil && recorded.plan == nil && recorded.workflow == nil)
        #expect(recorded.cwd == nil && recorded.task == nil && recorded.applicationURL == nil)
        #expect(recorded.tool == "ExitPlanMode" && recorded.toolCallID == "call-9" && recorded.promptId == "prompt-4")
        #expect(recorded.pendingReply?.id == fatReply.id && recorded.pendingReply?.kind == .elicitation)

        session.projectName = "FallbackRepo"
        session.task = TaskTitle.untitled
        #expect(session.displayTitle == "FallbackRepo" && ActivityQuery.matchesSearch(session, needle: "FallbackRepo"))

        // Legacy sessions-v2.json containing fat unslimmed events decodes cleanly and slims on decode.
        let encoded = try JSONEncoder().encode(session)
        var raw = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw["events"] = try JSONSerialization.jsonObject(with: try JSONEncoder().encode([ev]))
        let decoded = try JSONDecoder().decode(AgentSession.self, from: try JSONSerialization.data(withJSONObject: raw))
        #expect(decoded.events.first?.origin == nil && decoded.events.first?.plan == nil)
        #expect(decoded.events.first?.pendingReply?.id == fatReply.id && decoded.events.first?.toolCallID == "call-9")
    }

    @Test func sessionHistoryMigratesLegacyV2JSONAndRunsWAL() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("hist-mig-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("sessions-v2.json")
        let sqliteURL = dir.appendingPathComponent("sessions-v3.sqlite")
        let saved = [
            AgentSession(event: makeEvent("codex:old", .completed, provider: .codex, at: 10, task: "Done task")),
            AgentSession(event: makeEvent("claude-code:active", .running, at: 20, task: "Active task")),
        ]
        try JSONEncoder().encode(saved).write(to: legacyURL)

        let history = SessionHistory(url: sqliteURL)
        let migrated = try history.load()
        #expect(migrated.notice == nil && Set(migrated.sessions.map(\.id)) == ["codex:old", "claude-code:active"])
        #expect(fm.fileExists(atPath: sqliteURL.path) && !fm.fileExists(atPath: legacyURL.path))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("sessions-v2.migrated.json").path))
        #expect((try fm.attributesOfItem(atPath: sqliteURL.path)[.posixPermissions] as? Int) == 0o600)

        var db: OpaquePointer?
        #expect(sqlite3_open_v2(sqliteURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(sqlite3_column_text(stmt, 0).map { String(cString: $0).lowercased() } == "wal")
        #expect(try history.load().sessions.map(\.id) == ["claude-code:active", "codex:old"])
    }

    @Test func sessionHistoryAppliesIncrementalUpsertsAndDeletions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hist-delta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = SessionHistory(url: dir.appendingPathComponent("sessions.sqlite"))

        let first = AgentSession(event: makeEvent("a", .running, at: 10, activity: "Start"))
        let second = AgentSession(event: makeEvent("b", .completed, at: 20, activity: "Done"))
        try history.save([first, second])

        var updatedFirst = first
        updatedFirst.apply(makeEvent("a", .completed, hook: .stop, at: 30, activity: "Finished"))
        let third = AgentSession(event: makeEvent("c", .thinking, at: 40, activity: "New"))
        try history.apply(upserts: [updatedFirst, third], deletions: ["b"])

        let loaded = try history.load().sessions
        #expect(loaded.map(\.id) == ["c", "a"])
        #expect(loaded.first { $0.id == "a" }?.activity == "Finished")
    }

    @Test func sessionHistoryRecoversCorruptSQLiteAndLegacyFiles() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("hist-corrupt-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let sqliteURL = dir.appendingPathComponent("sessions-v3.sqlite")
        let legacyURL = dir.appendingPathComponent("sessions-v2.json")
        let history = SessionHistory(url: sqliteURL)

        // Corrupt legacy JSON is moved aside with a recovery notice.
        try Data("{ bad json".utf8).write(to: legacyURL)
        let recoveredLegacy = try history.load()
        #expect(recoveredLegacy.sessions.isEmpty && recoveredLegacy.notice?.contains("Recovered unreadable") == true)
        #expect(!fm.fileExists(atPath: legacyURL.path))

        // Corrupt non-SQLite header file is moved aside.
        try Data("not a sqlite database".utf8).write(to: sqliteURL)
        let recoveredHeader = try history.load()
        #expect(recoveredHeader.sessions.isEmpty && recoveredHeader.notice?.contains("Recovered unreadable") == true)
        #expect(!fm.fileExists(atPath: sqliteURL.path))

        // Valid SQLite header with corrupt interior pages also recovers cleanly.
        var corruptPages = Data("SQLite format 3\0".utf8)
        corruptPages.append(Data(repeating: 0xFF, count: 4096))
        try corruptPages.write(to: sqliteURL)
        let recoveredPages = try history.load()
        #expect(recoveredPages.sessions.isEmpty && recoveredPages.notice?.contains("Recovered unreadable") == true)
    }

    @Test @MainActor func sessionStoreIndexesCollapsedSummaryAndShortCircuits() async throws {
        let store = SessionStore()
        #expect(store.session(nil) == nil)
        let initialVersion = store.version
        store.completeUnknown()
        #expect(store.version == initialVersion)

        store.ingest(makeEvent("root", .running, at: 1))
        store.ingest(makeEvent("child", .executingTool, at: 2, parent: "root"))
        let rootSession = try #require(store.session("root"))
        let childSession = try #require(store.session("child"))
        #expect(store.parent(of: childSession)?.id == "root")
        #expect(store.children(of: rootSession).map(\.id) == ["child"])
        #expect(store.group(containing: "child")?.id == "root")

        // Steady-state tool transitions must NOT fire @Observable invalidation on collapsedSummary.
        let summaryInvalidated = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking { store.collapsedSummary } onChange: { summaryInvalidated.withLock { $0 = true } }
        store.ingest(makeEvent("root", .editing, hook: .preToolUse, at: 3))
        store.ingest(makeEvent("root", .running, hook: .postToolUse, at: 4))
        #expect(!summaryInvalidated.withLock { $0 })
        #expect(store.collapsedSummary.activeCount == 1 && store.collapsedSummary.collapsedState == .running)

        await confirmation("Attention changes collapsedSummary") { changed in
            _ = withObservationTracking { store.collapsedSummary } onChange: { changed() }
            store.ingest(makeEvent("root", .waitingForUser, hook: .permissionRequest, at: 5))
        }
        #expect(store.collapsedSummary.attentionCount == 1 && store.collapsedSummary.primaryAttentionSessionID == "root")

        // Restore skips origin.isRunning for already-completed sessions and settles dead active ones.
        let deadOrigin = AgentOrigin(processIdentifier: 999_999)
        var finished = AgentSession(event: makeEvent("done", .failed, at: 10, origin: deadOrigin))
        finished.completedAt = Date(timeIntervalSince1970: 10)
        store.restore([finished, AgentSession(event: makeEvent("dead", .running, at: 20, origin: deadOrigin))])
        #expect(store.session("done")?.state == .failed && store.session("dead")?.state == .completed)
        #expect(!store.hasUnknownSessions)

        // Live sessions win during mergeRestored and persistence deltas track exact upserts & deletions.
        let fresh = SessionStore()
        fresh.ingest(makeEvent("shared", .editing, at: 50, activity: "Live edit"))
        fresh.mergeRestored([
            AgentSession(event: makeEvent("shared", .running, at: 10, activity: "Old saved")),
            AgentSession(event: makeEvent("archived", .completed, at: 5, activity: "Archived")),
        ])
        #expect(fresh.session("shared")?.activity == "Live edit" && fresh.session("archived")?.state == .completed)
        let delta = fresh.consumePersistenceDelta()
        #expect(delta.upserts.map(\.id) == ["shared"] && delta.deletions.isEmpty)
        fresh.prune(completedBefore: Date(timeIntervalSince1970: 20))
        #expect(fresh.consumePersistenceDelta().deletions == ["archived"])
    }

    @Test @MainActor func notificationsSkipRedundantRemoveDeliveredCallsOnToolFlips() throws {
        let suite = "notif-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var added: [String] = []
        var removed: [[String]] = []
        let notifications = Notifications(defaults: defaults, addRequest: { added.append($0.identifier) },
                                          removeDelivered: { removed.append($0) })

        var session = AgentSession(event: makeEvent("s1", .thinking, hook: .userPromptSubmit, at: 1))
        notifications.sessionChanged(session, from: nil, waitingCount: 0, canAnswer: false)
        for (index, state) in [AgentState.executingTool, .running, .editing, .running].enumerated() {
            let previous = session
            session.apply(makeEvent("s1", state, hook: state == .running ? .postToolUse : .preToolUse, at: TimeInterval(index + 2)))
            notifications.sessionChanged(session, from: previous, waitingCount: 0, canAnswer: false)
        }
        #expect(added.isEmpty && removed.isEmpty)

        defaults.set(true, forKey: AppPreferences.Key.attentionNotificationsEnabled)
        let beforeWait = session
        session.apply(makeEvent("s1", .waitingForUser, hook: .permissionRequest, at: 10))
        notifications.sessionChanged(session, from: beforeWait, waitingCount: 1, canAnswer: false)
        #expect(added == ["s1"] && removed.isEmpty)

        let beforeResume = session
        session.apply(makeEvent("s1", .running, hook: .postToolUse, at: 11))
        notifications.sessionChanged(session, from: beforeResume, waitingCount: 0, canAnswer: false)
        #expect(removed == [["s1"]])

        let beforeEdit = session
        session.apply(makeEvent("s1", .editing, hook: .preToolUse, at: 12))
        notifications.sessionChanged(session, from: beforeEdit, waitingCount: 0, canAnswer: false)
        notifications.clear("s1")
        #expect(removed.count == 1)

        let beforeSecondWait = session
        session.apply(makeEvent("s1", .waitingForUser, hook: .permissionRequest, at: 15))
        notifications.sessionChanged(session, from: beforeSecondWait, waitingCount: 1, canAnswer: false)
        notifications.handleResponse(sessionID: "s1", replyID: nil, action: Notifications.Action.open)
        notifications.clear("s1")
        #expect(removed.count == 1)
    }

    @Test @MainActor func integrationsThrottleConnectedUpdatesAndCacheDetectedProviders() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("integ-\(UUID().uuidString)")
        let relay = home.appendingPathComponent("bundle/agentnotch-hook")
        try fm.createDirectory(at: relay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: relay)
        try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }

        let integrations = Integrations(installer: HookInstaller(home: home, bundledRelay: relay))
        #expect(integrations.detectedUninstalled.isEmpty)
        await integrations.refreshDetected()
        #expect(integrations.detectedUninstalled == [.claudeCode])

        // Removing the directory on disk does not hit FileManager inside detectedUninstalled until refreshed.
        try fm.removeItem(at: home.appendingPathComponent(".claude"))
        #expect(integrations.detectedUninstalled == [.claudeCode])
        await integrations.refreshDetected()
        #expect(integrations.detectedUninstalled.isEmpty)

        await integrations.install(.codex, answering: false)
        let t0 = Date(timeIntervalSince1970: 1_000)
        integrations.noteEvent(from: .codex, hook: .preToolUse, now: t0)
        #expect(integrations.status(of: .codex) == .connected(lastEvent: t0))

        let statusMutated = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking { integrations.status } onChange: { statusMutated.withLock { $0 = true } }
        integrations.noteEvent(from: .codex, hook: .postToolUse, now: t0.addingTimeInterval(5))
        #expect(!statusMutated.withLock { $0 } && integrations.status(of: .codex) == .connected(lastEvent: t0))

        integrations.noteEvent(from: .codex, hook: .postToolUse, now: t0.addingTimeInterval(25))
        #expect(statusMutated.withLock { $0 } && integrations.status(of: .codex) == .connected(lastEvent: t0.addingTimeInterval(25)))
    }

    @Test @MainActor func runtimeMergesLiveStartupHooksAndSettlesExitedCursorProcessWithoutPolling() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("rt-\(UUID().uuidString.prefix(8))")
        let socket = home.appendingPathComponent("agent.sock")
        let history = SessionHistory(url: home.appendingPathComponent("sessions.sqlite"))
        defer { try? fm.removeItem(at: home) }

        try history.save([
            AgentSession(event: makeEvent("claude-code:persisted", .running, at: 10, task: "Old")),
            AgentSession(event: makeEvent("claude-code:live", .running, at: 10, task: "Stale")),
        ])

        let runtime = AppRuntime(
            socketURL: socket, history: history, installer: HookInstaller(home: home, bundledRelay: nil),
            saveDebounce: .milliseconds(80), reconnectGrace: 0.2
        )
        runtime.start()
        defer { runtime.stop() }

        let liveRequest = HookRequest(provider: "claude-code", event: "PreToolUse", answer: false, parentPID: 0,
                                      environment: [:], payload: Data(#"{"session_id":"live","tool_name":"Bash"}"#.utf8))
        var delivered = false
        for _ in 0..<40 {
            if HookSocket.send(liveRequest, to: socket, timeout: 1) != nil { delivered = true; break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(delivered)
        await runtime.waitForHistoryLoad()
        for _ in 0..<40 where runtime.store.session("claude-code:live")?.state != .executingTool {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(runtime.store.session("claude-code:live")?.state == .executingTool)
        #expect(runtime.store.session("claude-code:persisted")?.state == .unknown)

        // Live Cursor process exit settles automatically via DispatchSourceProcess (zero 3s polling).
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        let cursorOrigin = AgentOrigin(bundleIdentifier: "com.apple.Terminal", processIdentifier: child.processIdentifier, tty: "/dev/ttys001")
        runtime.store.ingest(makeEvent("cursor:watched", .running, provider: .cursor, at: 100, origin: cursorOrigin))
        #expect(runtime.store.exitWatchedPIDs.contains(child.processIdentifier))

        child.terminate()
        child.waitUntilExit()

        for _ in 0..<40 where runtime.store.session("cursor:watched")?.state != .completed {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(runtime.store.session("cursor:watched")?.state == .completed)

        for _ in 0..<30 where runtime.store.session("claude-code:persisted")?.state != .completed {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(runtime.store.session("claude-code:persisted")?.state == .completed)

        runtime.stop()
        let onDisk = try history.load().sessions
        #expect(onDisk.first { $0.id == "cursor:watched" }?.state == .completed)
        #expect(onDisk.first { $0.id == "claude-code:live" }?.state == .executingTool)
    }
}
