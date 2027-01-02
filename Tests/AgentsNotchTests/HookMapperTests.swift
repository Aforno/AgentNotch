import AgentsNotchCore
import Foundation
import Testing
@testable import AgentsNotch

private let home = FileManager.default.temporaryDirectory.appendingPathComponent("mapper-\(UUID().uuidString)")

private func intake(_ json: String, provider: String? = "claude-code", answer: Bool = false) -> HookIntake? {
    HookMapper.intake(HookRequest(provider: provider, event: nil, answer: answer, parentPID: 0, environment: [:],
                                  payload: Data(json.utf8)), home: home)
}

private func object(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["hookSpecificOutput"] as? [String: Any]
}

struct HookMapperTests {
    @Test func claudeToolUseRunsAndStopCompletes() throws {
        let tool = try #require(intake(#"{"hook_event_name":"PreToolUse","session_id":"s","tool_name":"Bash","tool_input":{"command":"ls"}}"#))
        #expect(tool.events.first?.sessionId == "claude-code:s")
        #expect(tool.events.first?.state == .executingTool)
        let stop = try #require(intake(#"{"hook_event_name":"Stop","session_id":"s","last_assistant_message":"Done."}"#))
        #expect(stop.events.first?.state == .completed)
        #expect(stop.events.first?.activity == "Done.")
    }

    @Test func claudeInterruptSettlesOnlyItsOwnTurn() throws {
        func event(_ name: String, prompt: String) throws -> AgentEvent {
            let json = #"""
            {"hook_event_name":"\#(name)","session_id":"s","prompt_id":"\#(prompt)","tool_name":"Bash"}
            """#
            return try #require(intake(json, answer: true)?.events.first)
        }
        var session = AgentSession(event: try event("UserPromptSubmit", prompt: "first"))
        session.apply(try event("UserPromptSubmit", prompt: "next"))
        for _ in 0..<AgentSession.eventLimit {
            session.apply(try event("PostToolUse", prompt: "next"))
        }
        session = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        let approval = try event("PermissionRequest", prompt: "next")
        let reply = try #require(approval.pendingReply)
        session.apply(approval)
        session.apply(try event("Interrupt", prompt: "first"))
        session.apply(try event("PermissionRequest", prompt: "first"))
        #expect(session.state == .waitingForUser)
        #expect(session.pendingReplies == [reply])

        let cancelled = #"""
        {"session_id":"s","prompt_id":"next","hook_event_name":"Interrupt","source":"user","reason":"permission_denied","via":"terminal"}
        """#
        let interrupt = try #require(intake(cancelled)?.events.first)
        session.apply(interrupt)
        for _ in 0...AgentSession.eventLimit {
            session.apply(try event("PostToolUse", prompt: "next"))
        }
        session = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        session.apply(try event("Stop", prompt: "next"))
        session.apply(try event("UserPromptSubmit", prompt: "next"))
        #expect(session.state == .completed && session.activity == "Stopped")
        #expect(session.completedAt == interrupt.timestamp)
        #expect(session.pendingReplies.isEmpty)
        #expect(session.endedByClaudeInterrupt)
        session.apply(try event("SessionStart", prompt: "third"))
        #expect(session.state == .starting && !session.endedByClaudeInterrupt)
        session.apply(try event("UserPromptSubmit", prompt: "third"))
        #expect(session.state == .thinking)
    }

    @Test func promptSetsTheTaskTitle() throws {
        let prompt = try #require(intake(#"{"hook_event_name":"UserPromptSubmit","session_id":"s","prompt":"Fix the login bug"}"#))
        #expect(prompt.events.first?.state == .thinking)
        #expect(prompt.events.first?.task == "Fix the login bug")
    }

    @Test func subagentsNestUnderTheirParent() throws {
        let start = try #require(intake(#"{"hook_event_name":"SubagentStart","session_id":"s","agent_id":"a1","agent_type":"reviewer"}"#))
        #expect(start.events.first?.sessionId == "claude-code:s:a1")
        #expect(start.events.first?.parentSessionId == "claude-code:s")
    }

    @Test func unknownPayloadsAreDropped() {
        #expect(intake(#"{"hook_event_name":"Stop"}"#) == nil)
        #expect(intake("not json") == nil)
        #expect(intake(#"{"hook_event_name":"Stop","session_id":"s"}"#, provider: "nope") == nil)
    }

    @Test func unreadableHooksAreReportedAsDrift() throws {
        func report(_ json: String, provider: String = "claude-code") -> UnrecognizedHook? {
            HookMapper.read(HookRequest(provider: provider, event: nil, answer: false, parentPID: 0, environment: [:],
                                        payload: Data(json.utf8)), home: home).unrecognized
        }
        #expect(report(#"{"hook_event_name":"Stop","session_id":"s"}"#) == nil)
        let unknown = try #require(report(#"{"hook_event_name":"PreCompact","session_id":"s"}"#))
        #expect(unknown.problem == .unknownEvent && unknown.summary == "Unknown event PreCompact")
        let numeric = try #require(report(#"{"hook_event_name":"Stop","session_id":42}"#))
        #expect(numeric.problem == .unreadablePayload && numeric.summary == "Couldn't read a Stop payload")
        #expect(try #require(report("not json", provider: "cursor")).provider == .grok)
        #expect(report(#"{"hook_event_name":"Stop"}"#, provider: "nope") == nil)
    }

    @MainActor @Test func driftReportsClearOnACleanReadOrAUserReset() async {
        let integrations = Integrations(installer: HookInstaller(home: home, bundledRelay: nil))
        let stale = UnrecognizedHook(provider: .claudeCode, event: "Stop", problem: .unreadablePayload, payload: Data())
        integrations.noteUnrecognized(stale)
        integrations.noteEvent(from: .claudeCode, hook: .preToolUse)
        #expect(integrations.unrecognized[.claudeCode] != nil)
        integrations.noteEvent(from: .claudeCode, hook: .stop)
        #expect(integrations.unrecognized[.claudeCode] == nil)

        integrations.noteUnrecognized(UnrecognizedHook(provider: .claudeCode, event: "PreCompact", problem: .unknownEvent, payload: Data()))
        integrations.noteEvent(from: .claudeCode, hook: .stop)
        #expect(integrations.unrecognized[.claudeCode]?.event == "PreCompact")
        await integrations.uninstall(.claudeCode)
        #expect(integrations.unrecognized[.claudeCode] == nil)
        integrations.noteUnrecognized(stale)
        #expect(integrations.unrecognized[.claudeCode] == nil)
    }

    @Test func everyInstalledEventIsOneTheMapperKnows() {
        for provider in AgentProvider.allCases {
            for event in provider.hookSpecs.flatMap(\.events) {
                #expect(HookEventName(alias: event) != nil, "\(provider.displayName) installs \(event)")
            }
        }
    }

    @Test func codexTitleFindsTheNewestUsableExactMatch() throws {
        let directory = home.appendingPathExtension(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = directory.appendingPathComponent("session_index.jsonl")
        let rows = #"""
        {"id":"target","thread_name":"Original"}
        {"id":"target","threadName":"Renamed"}
        {"id":"target","thread_name":"Untitled task"}
        {"id":"target-extra","thread_name":"Mentions target"}
        {"id":"target","thread_name":
        """#
        try Data(rows.utf8).write(to: index)
        #expect(ProviderContext.codexTitle("target", home: directory) == "Renamed")
        #expect(ProviderContext.codexTitle("unknown", home: directory) == nil)

        let updated = rows + "\n" + #"{"id":"target","thread_name":"Latest"}"#
        try Data(updated.utf8).write(to: index)
        #expect(ProviderContext.codexTitle("target", home: directory) == "Latest")
    }

    @Test(arguments: ["", "\n\n"])
    func codexTitleSkipsTheFirstNonemptyRecordOfATruncatedIndex(_ leadingBreaks: String) throws {
        let directory = home.appendingPathExtension(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rows = leadingBreaks + #"{"id":"cut","thread_name":"Partial"}"# + "\n" + #"{"id":"next","thread_name":"Whole"}"# + "\n"
        var data = Data(("prefix" + rows).utf8)
        data.append(Data(repeating: 0x20, count: (8 << 20) - rows.utf8.count))
        try data.write(to: directory.appendingPathComponent("session_index.jsonl"))
        #expect(ProviderContext.codexTitle("cut", home: directory) == nil)
        #expect(ProviderContext.codexTitle("next", home: directory) == "Whole")
    }

    @Test func codexFindsAutoReviewAcrossChunkBoundariesInLongTurns() throws {
        let url = home.appendingPathExtension(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let context = #"{"type":"turn_context","payload":{"turn_id":"t","approvals_reviewer":"auto_review"}}"#
        var data = Data((context + "\n").utf8)
        // Place a chunk boundary inside the turn record, followed by one large tool output.
        data.append(Data(#"{"type":"response_item","payload":""#.utf8))
        data.append(Data(repeating: 0x61, count: (9 << 20) + 40 - data.count))
        data.append(Data("\"}\n".utf8))
        try data.write(to: url)
        let json = #"{"hook_event_name":"PermissionRequest","session_id":"s","turn_id":"t","transcript_path":"\#(url.path)","tool_name":"Bash"}"#
        let result = try #require(intake(json, provider: "codex", answer: true))
        #expect(result.events.isEmpty)
        #expect(result.prompt == nil)
    }

    @Test func codexCachesOnlyTheMatchingTurnAndRespectsExplicitReviewers() throws {
        let url = home.appendingPathExtension(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let context = #"{"type":"turn_context","payload":{"turn_id":"t","approvals_reviewer":"guardian_subagent"}}"#
        try Data(context.utf8).write(to: url)
        func hook(_ event: String, turn: String = "t", reviewer: String = "") throws -> HookIntake {
            let json = #"""
            {"hook_event_name":"\#(event)","session_id":"s","turn_id":"\#(turn)",
             "transcript_path":"\#(url.path)","tool_name":"Bash","approvals_reviewer":"\#(reviewer)"}
            """#
            return try #require(intake(json, provider: "codex", answer: true))
        }
        _ = try hook("PreToolUse")
        try Data().write(to: url)
        #expect(try hook("PermissionRequest").events.isEmpty)
        #expect(try hook("PermissionRequest", reviewer: "user").prompt != nil)
        #expect(try hook("PermissionRequest", turn: "next").prompt != nil)
        #expect(try hook("PermissionRequest", turn: "next", reviewer: "auto_review").events.isEmpty)
    }

    @Test func permissionRequestHoldsOnlyInAnswerMode() throws {
        let json = #"{"hook_event_name":"PermissionRequest","session_id":"s","tool_name":"Bash","tool_input":{"command":"rm -rf build"}}"#
        #expect(try #require(intake(json)).prompt == nil)
        let held = try #require(intake(json, answer: true))
        let prompt = try #require(held.prompt)
        #expect(prompt.kind == .permission(detail: "rm -rf build"))
        #expect(held.events.first?.pendingReply == prompt)
    }

    @Test func askUserQuestionBecomesQuestions() throws {
        let json = #"""
        {"hook_event_name":"PreToolUse","session_id":"s","tool_name":"AskUserQuestion","tool_input":{"questions":[
          {"question":"Which DB?","header":"DB","multiSelect":false,"options":[{"label":"Postgres"},{"label":"SQLite"}]}]}}
        """#
        let held = try #require(intake(json, answer: true))
        guard case let .questions(questions)? = held.prompt?.kind else { Issue.record("no questions"); return }
        #expect(questions.map(\.text) == ["Which DB?"])
        #expect(questions[0].options.map(\.label) == ["Postgres", "SQLite"])

        let answered = try #require(object(HookMapper.output(for: .answers(["Which DB?": ["SQLite"]]),
                                                             provider: .claudeCode, payload: held.payload)))
        #expect(answered["permissionDecision"] as? String == "allow")
        #expect((answered["updatedInput"] as? [String: Any])?["answers"] as? [String: String] == ["Which DB?": "SQLite"])

        let invented = try #require(object(HookMapper.output(for: .answers(["Which DB?": ["Oracle"]]),
                                                             provider: .claudeCode, payload: held.payload)))
        #expect(invented["permissionDecision"] as? String == "deny")
        #expect(try #require(intake(json, provider: "codex", answer: true)).prompt == nil)
    }

    @Test(arguments: [
        #"{"question":"Pick","options":["A","A"]}"#,
        #"{"question":"Pick","options":["A",{}]}"#,
        #"{"question":"Pick","options":["A"]},{"question":"Pick","options":["B"]}"#,
    ])
    func ambiguousQuestionsFallBackToTheProvider(_ questions: String) throws {
        let json = #"""
        {"hook_event_name":"PreToolUse","session_id":"s","tool_name":"AskUserQuestion","tool_input":{"questions":[\#(questions)]}}
        """#
        let result = try #require(intake(json, answer: true))
        #expect(result.prompt == nil)
        #expect(result.events.first?.state == .waitingForUser)
    }

    @Test func permissionDecisionsSerialize() throws {
        let held = try #require(intake(#"{"hook_event_name":"PermissionRequest","session_id":"s","tool_name":"Bash"}"#, answer: true))
        let allow = try #require(object(HookMapper.output(for: .allow, provider: .claudeCode, payload: held.payload)))
        #expect((allow["decision"] as? [String: String])?["behavior"] == "allow")
        let deny = try #require(object(HookMapper.output(for: .deny, provider: .claudeCode, payload: held.payload)))
        #expect((deny["decision"] as? [String: String])?["behavior"] == "deny")

        let openCode = try #require(intake(#"{"hook_event_name":"PermissionRequest","session_id":"s","tool_name":"bash"}"#,
                                           provider: "opencode", answer: true))
        #expect(openCode.prompt?.kind == .permission(detail: "Allow command?"))
        let openCodeAllow = try #require(object(HookMapper.output(for: .allow, provider: .openCode, payload: openCode.payload)))
        #expect((openCodeAllow["decision"] as? [String: String])?["behavior"] == "allow")
    }

    @Test func passiveResponsesMatchEachProvider() {
        #expect(HookRequest.passiveResponse(provider: "claude-code", event: "Stop").isEmpty)
        #expect(HookRequest.passiveResponse(provider: "antigravity", event: "stop") == Data("{\"decision\":\"stop\"}\n".utf8))
        #expect(HookRequest.passiveResponse(provider: "codex", event: "Stop") == Data("{}\n".utf8))
    }

    @Test func relayKeepsOnlyProviderOwnedSessionLinks() throws {
        for (link, allowed) in [("https://claude.ai/chat/s", true), ("https://claude.ai.example.org/chat/s", false),
                                ("http://claude.ai/chat/s", false)] {
            let request = HookRequest(provider: "claude-code", event: "SessionStart", answer: false, parentPID: 0,
                                      environment: ["AGENTS_NOTCH_APPLICATION_URL": link], payload: Data(#"{"session_id":"s"}"#.utf8))
            let event = try #require(HookMapper.intake(request, home: home)?.events.first)
            let session = AgentSession(event: event)
            #expect(session.applicationURL?.absoluteString == (allowed ? link : nil))
            if allowed { #expect(OpenDestination.all(for: session).first == .session(try #require(URL(string: link)))) }
        }
    }

    @Test func grokBuildResumesSavedCursorConversations() throws {
        let prompt = #"{"hook_event_name":"beforeSubmitPrompt","conversation_id":"desktop","prompt":"Review changes"}"#
        let event = try #require(intake(prompt, provider: "cursor")?.events.first)
        #expect(event.provider == .grok)
        #expect(event.sessionId == "cursor:desktop")
        let encoded = try JSONEncoder().encode(AgentSession(event: event))
        let legacy = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: #""grok""#, with: #""cursor""#)
        let saved = try JSONDecoder().decode(AgentSession.self, from: Data(legacy.utf8))
        #expect(saved.provider == .grok)
        #expect(saved.events.first?.provider == .grok)
        #expect(saved.id == event.sessionId)
    }

    @Test func grokReadsWorkflowOnRestoreAndLeavesANewPromptActive() throws {
        let fixture = home.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let run = fixture.appendingPathComponent(".grok/sessions/%2Fproject/s/workflows/run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let state = run.appendingPathComponent("state.json")
        try Data(#"{"state":{"run_id":"run","name":"Review","status":"running"}}"#.utf8).write(to: state)
        var saved = AgentSession(event: AgentEvent(sessionId: "grok:s", provider: .grok, state: .running, activity: "", cwd: "/project"))
        saved.markUnknown()
        saved.restoreWorkflow(try #require(ProviderContext.restoredWorkflow(for: saved, home: fixture)))
        #expect(saved.state == .running)
        #expect(saved.workflows.first?.id == "run")

        try Data(#"{"state":{"run_id":"run","name":"Review","status":"completed"}}"#.utf8).write(to: state)
        let json = #"{"session_id":"s","cwd":"/project","prompt":"Next task"}"#
        let request = HookRequest(provider: "grok", event: "UserPromptSubmit", answer: false, parentPID: 0,
                                  environment: [:], payload: Data(json.utf8))
        let mapped = try #require(HookMapper.intake(request, home: fixture))
        #expect(mapped.events.map(\.state) == [.thinking])
    }

    @Test func grokSubagentStopLeavesTheParentWorkflowRunning() throws {
        let fixture = home.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let run = fixture.appendingPathComponent(".grok/sessions/%2Fproject/s/workflows/run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data(#"{"state":{"run_id":"run","name":"Review","status":"running"}}"#.utf8).write(to: run.appendingPathComponent("state.json"))
        func intake(_ event: String, _ json: String) throws -> HookIntake {
            try #require(HookMapper.intake(HookRequest(provider: "grok", event: event, answer: false, parentPID: 0,
                                                       environment: [:], payload: Data(json.utf8)), home: fixture))
        }

        let nested = try intake("Stop", #"{"session_id":"s","cwd":"/project","agent_type":"reviewer"}"#)
        #expect(nested.events.map(\.state) == [.running])
        let parent = try intake("Stop", #"{"session_id":"s","cwd":"/project"}"#)
        #expect(parent.events.map(\.state) == [.completed, .completed])
    }

    @Test func grokCompatibilityCallbackResumesWithAnEmptyNativeConfig() throws {
        let fixture = home.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let url = AgentProvider.grok.hooksURL(home: fixture)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"hooks":{}}"#.utf8).write(to: url)
        let request = HookRequest(provider: "claude-code", event: "Stop", answer: false, parentPID: 0,
                                  environment: ["GROK_HOOK_EVENT": "Stop"], payload: Data(#"{"session_id":"s"}"#.utf8))
        #expect(HookMapper.intake(request, home: fixture)?.provider == .grok)
    }
}
