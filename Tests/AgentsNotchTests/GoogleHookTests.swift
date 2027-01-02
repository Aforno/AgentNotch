import AgentsNotchCore
import Foundation
import Testing
@testable import AgentsNotch

struct GoogleHookTests {
    private func mapped(_ json: String, provider: String = "antigravity", event: String? = nil) throws -> AgentEvent {
        let request = HookRequest(provider: provider, event: event, answer: false, parentPID: 0, environment: [:], payload: Data(json.utf8))
        return try #require(HookMapper.intake(request)?.events.first)
    }

    @Test func nativeStartAndModelCallsTrackOneTurnUntilStop() throws {
        let start = try mapped(#"""
        {"hookEventName":"SessionStart","conversationId":"s","rootConversationId":"s","workspacePaths":["/workspace/app"],"timestamp":1}
        """#)
        var session = AgentSession(event: start)
        #expect(session.id == "antigravity:s" && session.state == .starting)
        #expect(session.parentSessionId == nil && session.cwd == "/workspace/app")
        let first = try mapped(#"""
        {"hookEventName":"PreInvocation","conversationId":"s","invocationNum":0,"lastUserInput":"Fix the tests","timestamp":2}
        """#)
        session.apply(first)
        #expect(session.state == .thinking && session.task == "Fix the tests")
        session.apply(try mapped(#"{"hookEventName":"PreInvocation","conversationId":"s","invocationNum":1,"timestamp":60}"#))
        #expect(session.turnStartedAt == first.timestamp)
        #expect(session.events.count { $0.hook == .sessionStart } == 1)
        session.apply(try mapped(#"{"hookEventName":"Stop","conversationId":"s","terminationReason":"NO_TOOL_CALL","timestamp":65}"#))
        #expect(session.state == .completed)

        // Older relays supply the event via --event, with no native SessionStart.
        let next = try mapped(#"{"conversationId":"s","invocationNum":0,"timestamp":70}"#, event: "PreInvocation")
        session.apply(next)
        #expect(session.state == .thinking && session.turnStartedAt == next.timestamp)
    }

    @Test(arguments: [
        ("write_file", "Path"), ("edit_file", "Path"), ("write_to_file", "TargetFile"),
        ("replace_file_content", "TargetFile"), ("multi_replace_file_content", "target_file"), ("client_edit_file", "AbsolutePath"),
    ])
    func completedEditsKeepCurrentAndLegacyPaths(tool: String, key: String) throws {
        let event = try mapped(#"""
        {"hookEventName":"PostToolUse","conversationId":"child","rootConversationId":"s","cwd":"/workspace",
         "toolCall":{"id":"call-1","name":"\#(tool)","args":{"\#(key)":"app.swift","Content":"code"}},"error":""}
        """#)
        #expect(event.sessionId == "antigravity:child" && event.parentSessionId == "antigravity:s")
        #expect(event.toolCallID == "call-1" && event.activity == "Finished editing")
        #expect(AgentSession(event: event).recentFiles == ["/workspace/app.swift"])
    }

    @Test func failedEditsDoNotAddFilesAndLimitsDoNotReportSuccess() throws {
        let failed = try mapped(#"""
        {"hookEventName":"PostToolUse","conversationId":"s","toolCall":{"name":"edit_file","args":{"Path":"file"}},"error":"Read only"}
        """#)
        #expect(failed.hook == .postToolUseFailure && failed.file == nil && failed.state == .running)
        for reason in ["MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED", "MAX_STEPS_EXCEEDED"] {
            #expect(try mapped(#"{"conversationId":"s","terminationReason":"\#(reason)"}"#, event: "Stop").state == .failed)
        }
        #expect(try mapped(#"{"conversationId":"s","terminationReason":"USER_CANCELED"}"#, event: "Stop").activity == "Stopped")
    }

    @Test func legacyGeminiSessionResumesWithoutChangingIdentity() throws {
        let saved = Data(#"""
        {"id":"gemini-cli:s","provider":"gemini-cli","task":"Original","state":"completed","activity":"Done","startedAt":1,"updatedAt":2}
        """#.utf8)
        var session = try JSONDecoder().decode(AgentSession.self, from: saved)
        let prompt = try mapped(#"{"hook_event_name":"BeforeAgent","session_id":"s","prompt":"Continue"}"#, provider: "gemini-cli")
        #expect(prompt.sessionId == session.id && prompt.provider == session.provider)
        session.apply(prompt)
        #expect(session.state == .thinking && session.task == "Original")
        session.apply(try mapped(#"""
        {"hook_event_name":"AfterTool","session_id":"s","tool_name":"replace","tool_input":{"file_path":"/tmp/app.swift"}}
        """#, provider: "gemini-cli"))
        #expect(session.recentFiles == ["/tmp/app.swift"])
        session.apply(try mapped(#"{"hook_event_name":"AfterAgent","session_id":"s","prompt_response":"Done"}"#, provider: "gemini-cli"))
        #expect(session.state == .completed && session.activity == "Done")
    }
}
