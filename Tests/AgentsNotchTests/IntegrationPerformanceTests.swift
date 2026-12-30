import AgentsNotchCore
import Foundation
import Observation
import os
import Testing
@testable import AgentsNotch

struct IntegrationPerformanceTests {
    private func tempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))")
    }

    @Test func passiveFastPathDefersMappingUntilPostCloseClosureAndStripsPromptWhenNotAnswering() throws {
        let dir = tempDir("fastpath")
        defer { try? FileManager.default.removeItem(at: dir) }

        let published = OSAllocatedUnfairLock(initialState: [HookIntake]())
        let reported = OSAllocatedUnfairLock(initialState: [UnrecognizedHook]())

        // Passive tool hook returns `.reply(passive)` immediately without publishing until closure runs.
        let toolRequest = HookRequest(
            provider: "claude-code", event: "PreToolUse", answer: false, parentPID: getpid(),
            environment: ["TERM_PROGRAM": "ghostty"],
            payload: Data(#"{"session_id":"fast1","tool_name":"Bash","tool_input":{"command":"ls"}}"#.utf8)
        )
        let toolResult = AppRuntime.respond(
            to: toolRequest, answering: true,
            publish: { intake in published.withLock { $0.append(intake) } },
            report: { hook in reported.withLock { $0.append(hook) } }
        )
        if case let .reply(data) = toolResult.response {
            #expect(data == HookRequest.passiveResponse(provider: "claude-code", event: "PreToolUse"))
        } else {
            Issue.record("Expected passive reply for non-holdable PreToolUse")
        }
        #expect(published.withLock { $0.isEmpty })
        toolResult.publish()
        let toolIntake = try #require(published.withLock { $0.first })
        #expect(toolIntake.events.first?.state == .executingTool)
        #expect(toolIntake.events.first?.origin?.terminalProgram == "ghostty")
        #expect(toolIntake.events.first?.origin?.processIdentifier == getpid())
        #expect(toolIntake.prompt == nil)

        // Holdable hook with answering disabled takes passive fast-path and strips pendingReply.
        let permRequest = HookRequest(
            provider: "codex", event: "PermissionRequest", answer: true, parentPID: 0, environment: [:],
            payload: Data(#"{"session_id":"fast2","tool_name":"Bash","tool_input":{"command":"rm -rf x"}}"#.utf8)
        )
        let permResult = AppRuntime.respond(
            to: permRequest, answering: false,
            publish: { intake in published.withLock { $0.append(intake) } },
            report: { hook in reported.withLock { $0.append(hook) } }
        )
        if case let .reply(data) = permResult.response {
            #expect(data == HookRequest.passiveResponse(provider: "codex", event: "PermissionRequest"))
        } else {
            Issue.record("Expected passive reply when answering is disabled")
        }
        permResult.publish()
        let permIntake = try #require(published.withLock { $0.last })
        #expect(permIntake.prompt == nil)
        #expect(permIntake.events.first?.state == .waitingForUser)
        #expect(permIntake.events.first?.pendingReply == nil)

        // Unreadable passive hook reports drift inside post-close closure.
        let badRequest = HookRequest(
            provider: "codex", event: "Stop", answer: false, parentPID: 0, environment: [:],
            payload: Data("not-json".utf8)
        )
        let badResult = AppRuntime.respond(
            to: badRequest, answering: true,
            publish: { intake in published.withLock { $0.append(intake) } },
            report: { hook in reported.withLock { $0.append(hook) } }
        )
        #expect(reported.withLock { $0.isEmpty })
        badResult.publish()
        #expect(reported.withLock { $0.count == 1 && $0[0].problem == .unreadablePayload })
    }

    @Test @MainActor func runtimePassiveReplyClosesPromptlyAndHoldablePromptDeliversAnswerOverSocket() async throws {
        let dir = tempDir("rt-socket")
        let socket = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = AppRuntime(socketURL: socket, answering: { true })
        try runtime.startServer()
        defer { runtime.stop() }
        let (transitions, changes) = AsyncStream.makeStream(of: AgentState.self)
        runtime.store.onChange = { [weak runtime] in
            guard let store = runtime?.store else { return }
            if let session = store.session("claude-code:s2") {
                if session.pendingReply != nil || session.state == .running { changes.yield(session.state) }
            } else if let session = store.session("codex:s1") {
                changes.yield(session.state)
            }
        }

        // Passive hook replies and closes immediately while publishing to store.
        let passiveReq = HookRequest(
            provider: "codex", event: "PreToolUse", answer: false, parentPID: getpid(),
            environment: ["TERM_PROGRAM": "ghostty"],
            payload: Data(#"{"session_id":"s1","tool_name":"Bash","tool_input":{"command":"swift test"}}"#.utf8)
        )
        let passiveReply = try await blockingClient { HookSocket.send(passiveReq, to: socket, timeout: 2) }.value
        #expect(passiveReply == HookRequest.passiveResponse(provider: "codex", event: "PreToolUse"))
        #expect(try await next(from: transitions) == .executingTool)
        let active = try #require(runtime.store.session("codex:s1"))
        #expect(active.state == .executingTool)
        #expect(active.origin?.terminalProgram == "ghostty")

        // Holdable PermissionRequest stays open until runtime.answer delivers allow JSON.
        let holdReq = HookRequest(
            provider: "claude-code", event: "PermissionRequest", answer: true, parentPID: 0, environment: [:],
            payload: Data(#"{"session_id":"s2","tool_name":"Bash","tool_input":{"command":"git status"}}"#.utf8)
        )
        let holdTask = blockingClient { HookSocket.send(holdReq, to: socket, timeout: 5) }
        #expect(try await next(from: transitions) == .waitingForUser)
        let waiting = try #require(runtime.store.session("claude-code:s2"))
        #expect(runtime.canAnswer(waiting))
        runtime.answer(waiting, .allow)
        let decisionData = try #require(try await holdTask.value)
        #expect(String(decoding: decisionData, as: UTF8.self).contains(#""behavior":"allow""#))
        #expect(try await next(from: transitions) == .running)
    }

    @Test @MainActor func integrationsRefreshAllHoistsRelayPrepAndReportsMissingRelayOnlyForInstalled() async throws {
        let fm = FileManager.default
        let home = tempDir("refresh-all")
        let bundled = home.appendingPathComponent("bundle/agentnotch-hook")
        try fm.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: bundled)
        defer { try? fm.removeItem(at: home) }

        // With no detected providers, refreshAll does not copy relay or fail.
        let emptyIntegrations = Integrations(installer: HookInstaller(home: home, bundledRelay: nil))
        await emptyIntegrations.refreshAll(answering: false)
        #expect(AgentProvider.allCases.allSatisfy { emptyIntegrations.status(of: $0) == .notInstalled })
        #expect(!fm.fileExists(atPath: emptyIntegrations.installer.relay.path))

        // Install two providers, update bundled relay, then refreshAll updates relay once and refreshes both.
        let installer = HookInstaller(home: home, bundledRelay: bundled)
        let integrations = Integrations(installer: installer)
        await integrations.install(.codex, answering: false)
        await integrations.install(.claudeCode, answering: false)
        try Data("#!/bin/sh\necho v2\n".utf8).write(to: bundled)
        await integrations.refreshAll(answering: true)
        #expect(try Data(contentsOf: installer.relay) == Data("#!/bin/sh\necho v2\n".utf8))
        #expect(integrations.status(of: .codex) == .awaitingEvent)
        #expect(integrations.status(of: .claudeCode) == .awaitingEvent)
        #expect(integrations.status(of: .cursor) == .notInstalled)

        // When bundled relay is missing, refreshAll fails installed providers and leaves others .notInstalled.
        let broken = Integrations(installer: HookInstaller(home: home, bundledRelay: nil))
        await broken.refreshAll(answering: true)
        if case .failed = broken.status(of: .codex) {} else { Issue.record("Expected .failed for installed codex") }
        if case .failed = broken.status(of: .claudeCode) {} else { Issue.record("Expected .failed for installed claudeCode") }
        #expect(broken.status(of: .cursor) == .notInstalled)
    }

    @Test @MainActor func collapsedNotchSnapshotSkipsToolInvalidationsAndTracksRealTransitions() async throws {
        let runtime = AppRuntime()
        let store = runtime.store
        store.ingest(AgentEvent(
            sessionId: "claude-code:main", provider: .claudeCode, hook: .userPromptSubmit, state: .thinking,
            activity: "Thinking", timestamp: Date(timeIntervalSince1970: 10), task: "Audit perf"
        ))

        // Collapsed snapshot observes ONLY collapsedSummary; steady-state tool events fire 0 invalidations.
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        let initial = withObservationTracking {
            NotchRootView.snapshot(runtime: runtime, selectedID: nil, isHovering: false, finishedID: nil, pagedID: nil)
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        #expect(initial.presentation == .collapsed)
        #expect(initial.collapsedDisplay == CollapsedNotchDisplay(state: .running, providers: [.claudeCode], count: 1))

        for (offset, state) in [AgentState.executingTool, .running, .editing, .running].enumerated() {
            store.ingest(AgentEvent(
                sessionId: "claude-code:main", provider: .claudeCode,
                hook: state == .running ? .postToolUse : .preToolUse, state: state,
                activity: "Step \(offset)", timestamp: Date(timeIntervalSince1970: TimeInterval(20 + offset))
            ))
        }
        // Subagent start and completion under an active root also leave collapsedSummary unchanged.
        store.ingest(AgentEvent(
            sessionId: "claude-code:main:sub1", provider: .claudeCode, hook: .subagentStart, state: .starting,
            activity: "Subagent", timestamp: Date(timeIntervalSince1970: 30), parentSessionId: "claude-code:main"
        ))
        store.ingest(AgentEvent(
            sessionId: "claude-code:main:sub1", provider: .claudeCode, hook: .subagentStop, state: .completed,
            activity: "Done", timestamp: Date(timeIntervalSince1970: 31), parentSessionId: "claude-code:main"
        ))
        #expect(!invalidated.withLock { $0 })

        // Attention invalidates collapsed snapshot and transitions to .prompt.
        await confirmation("Attention invalidates collapsed snapshot") { changed in
            _ = withObservationTracking {
                NotchRootView.snapshot(runtime: runtime, selectedID: nil, isHovering: false, finishedID: nil, pagedID: nil)
            } onChange: { changed() }
            store.ingest(AgentEvent(
                sessionId: "claude-code:main", provider: .claudeCode, hook: .permissionRequest,
                state: .waitingForUser, activity: "Needs approval", timestamp: Date(timeIntervalSince1970: 40)
            ))
        }
        let promptSnap = NotchRootView.snapshot(
            runtime: runtime, selectedID: nil, isHovering: false, finishedID: nil, pagedID: nil
        )
        #expect(promptSnap.presentation == .prompt("claude-code:main"))
        #expect(promptSnap.attentionIDs == ["claude-code:main"])

        // Completing a known top-level session increments finishedAnnouncement even across repeated turns.
        store.ingest(AgentEvent(
            sessionId: "claude-code:main", provider: .claudeCode, hook: .stop, state: .completed,
            activity: "Done", timestamp: Date(timeIntervalSince1970: 50)
        ))
        let firstAnnouncement = try #require(store.collapsedSummary.finishedAnnouncement)
        #expect(firstAnnouncement.sessionID == "claude-code:main")

        store.ingest(AgentEvent(
            sessionId: "claude-code:main", provider: .claudeCode, hook: .userPromptSubmit, state: .thinking,
            activity: "Turn 2", timestamp: Date(timeIntervalSince1970: 60)
        ))
        store.ingest(AgentEvent(
            sessionId: "claude-code:main", provider: .claudeCode, hook: .stop, state: .completed,
            activity: "Done 2", timestamp: Date(timeIntervalSince1970: 70)
        ))
        let secondAnnouncement = try #require(store.collapsedSummary.finishedAnnouncement)
        #expect(secondAnnouncement.sessionID == "claude-code:main" && secondAnnouncement.seq > firstAnnouncement.seq)

        // Restored .unknown sessions settled by completeUnknown() must NOT emit a finishedAnnouncement.
        let coldStore = SessionStore()
        coldStore.restore([AgentSession(event: AgentEvent(
            sessionId: "codex:cold", provider: .codex, state: .running, activity: "Old",
            timestamp: Date(timeIntervalSince1970: 100)
        ))])
        #expect(coldStore.collapsedSummary.finishedAnnouncement == nil)
        coldStore.completeUnknown()
        #expect(coldStore.session("codex:cold")?.state == .completed)
        #expect(coldStore.collapsedSummary.finishedAnnouncement == nil)

        // Hover and detail selections resolve .list and .detail cleanly.
        let hoverSnap = NotchRootView.snapshot(
            runtime: runtime, selectedID: nil, isHovering: true, finishedID: nil, pagedID: nil
        )
        #expect(hoverSnap.presentation == .list)
        let detailSnap = NotchRootView.snapshot(
            runtime: runtime, selectedID: "claude-code:main", isHovering: false, finishedID: nil, pagedID: nil
        )
        #expect(detailSnap.presentation == .detail("claude-code:main"))
    }

    @Test @MainActor func activityCacheKeysOnStoreVersionAndHookMapperWarmsProjectIdentityOffMainActor() async throws {
        // ActivityCenterCache keyed on store.version skips group recomputation across query changes.
        let store = SessionStore()
        store.ingest(AgentEvent(
            sessionId: "codex:v1", provider: .codex, state: .running, activity: "Building",
            timestamp: Date(timeIntervalSince1970: 1_000), task: "Ship integration"
        ))
        let cache = ActivityCenterCache()
        let snap1 = cache.snapshot(
            for: store.userGroups, version: store.version, query: ActivityQuery(),
            grouped: true, expanded: [], collapsedMatches: []
        )
        let snap2 = cache.snapshot(
            for: store.userGroups, version: store.version, query: ActivityQuery(search: "integration"),
            grouped: true, expanded: [], collapsedMatches: []
        )
        let snap3 = cache.snapshot(
            for: store.userGroups, version: store.version, query: ActivityQuery(search: "integration"),
            grouped: true, expanded: [], collapsedMatches: []
        )
        #expect(cache.groupsComputations == 1 && cache.snapshotComputations == 2)
        #expect(snap1.sessionIDs == ["codex:v1"] && snap2.sessionIDs == ["codex:v1"] && snap3.sessionIDs == ["codex:v1"])

        store.ingest(AgentEvent(
            sessionId: "codex:v2", provider: .codex, state: .thinking, activity: "Thinking",
            timestamp: Date(timeIntervalSince1970: 1_005), task: "Second task"
        ))
        let snap4 = cache.snapshot(
            for: store.userGroups, version: store.version, query: ActivityQuery(),
            grouped: true, expanded: [], collapsedMatches: []
        )
        #expect(cache.groupsComputations == 2 && cache.snapshotComputations == 3)
        #expect(Set(snap4.sessionIDs) == ["codex:v1", "codex:v2"])

        // HookMapper.read warms ProjectIdentity off MainActor so AgentSession.setDirectory hits cache with zero disk reads.
        ProjectIdentity.clearCache()
        let checkout = try LinkedGitWorktree.make()
        defer { try? FileManager.default.removeItem(at: checkout.root); ProjectIdentity.clearCache() }

        let req = HookRequest(
            provider: "claude-code", event: "PreToolUse", answer: false, parentPID: 0, environment: [:],
            payload: Data(#"{"session_id":"wt1","cwd":"\#(checkout.worktree.path)","tool_name":"Read"}"#.utf8)
        )
        let event = try #require(await Task.detached { HookMapper.read(req).intake?.events.first }.value)
        // Delete `.git` before ingesting on MainActor to prove setDirectory hits the warmed in-memory cache.
        try FileManager.default.removeItem(at: checkout.worktree.appendingPathComponent(".git"))
        store.ingest(event)
        #expect(store.session("claude-code:wt1")?.projectName == checkout.repositoryName)
    }

    @Test @MainActor func pointerMonitorsSurviveMovingFromNotchedDisplayToNonNotchedExternalAndBack() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        defaults.set(false, forKey: AppPreferences.Key.showVirtualNotch)
        defaults.set(DisplayPreference.pointer.rawValue, forKey: AppPreferences.Key.displayPreference)

        var pointerLocation = NSPoint(x: 400, y: 400)
        var now: TimeInterval = 50.0
        let macbook = DisplayGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            notchWidth: 180, notchHeight: 32, hasPhysicalNotch: true
        )
        let external = DisplayGeometry(
            screenFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            notchWidth: 176, notchHeight: 30, hasPhysicalNotch: false
        )
        let runtime = AppRuntime()
        let controller = NotchPanelController(
            runtime: runtime, defaults: defaults, screenCountProvider: { 2 },
            hasAnyPhysicalNotchProvider: { true },
            geometryProvider: { _ in macbook.screenFrame.contains(pointerLocation) ? macbook : external },
            mouseLocationProvider: { pointerLocation }, clockProvider: { now }
        )
        #expect(controller.hasHostingView && controller.hasPointerMonitors && !runtime.surfaceHidden)

        // The window hides on the external display, but keeps the same SwiftUI state and monitors.
        let host = try #require(controller.window?.contentView)
        pointerLocation = NSPoint(x: 2000, y: 500)
        now += NotchPanelController.pointerCheckInterval + 0.01
        controller.handlePointerMoved()
        #expect(controller.window?.contentView === host && runtime.surfaceHidden)
        #expect(controller.hasPointerMonitors)

        // Move pointer back to notched MacBook display: notch reappears cleanly.
        pointerLocation = NSPoint(x: 500, y: 500)
        now += NotchPanelController.pointerCheckInterval + 0.01
        controller.handlePointerMoved()
        #expect(controller.window?.contentView === host && !runtime.surfaceHidden && controller.hasPointerMonitors)
    }

    @Test @MainActor func startupImmediateFlushIsPreservedAcrossAsyncHistoryLoad() async throws {
        let dir = tempDir("imm-flush")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = SessionHistory(url: dir.appendingPathComponent("sessions.sqlite"))
        let deadOrigin = AgentOrigin(processIdentifier: 999_999)
        try history.save([AgentSession(event: AgentEvent(
            sessionId: "codex:dead", provider: .codex, state: .running, activity: "Working",
            timestamp: Date(timeIntervalSince1970: 100), origin: deadOrigin
        ))])

        // A long interval distinguishes the immediate startup flush from a normal batched save.
        let runtime = AppRuntime(
            socketURL: dir.appendingPathComponent("agent.sock"), history: history,
            installer: HookInstaller(home: dir, bundledRelay: nil), saveInterval: .seconds(60)
        )
        runtime.start()
        defer { runtime.stop() }
        await runtime.waitForHistoryLoad()

        // Wait briefly for the immediate background SQLite write without calling stop().
        var persistedState: AgentState?
        for _ in 0..<40 {
            persistedState = try? history.load().sessions.first(where: { $0.id == "codex:dead" })?.state
            if persistedState == .completed { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(persistedState == .completed)
    }
}
