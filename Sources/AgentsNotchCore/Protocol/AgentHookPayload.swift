import Foundation

public enum AgentHookInputError: LocalizedError, Equatable {
    case inputTooLarge

    public var errorDescription: String? {
        "Hook input exceeds the 1 MiB safety limit."
    }
}

public enum AgentHookInput {
    public static let maximumBytes = 1_048_576

    public static func decode(_ data: Data) throws -> AgentHookPayload {
        guard data.count <= maximumBytes else { throw AgentHookInputError.inputTooLarge }
        return try JSONDecoder().decode(AgentHookPayload.self, from: data)
    }
}

/// Compatibility decoder for vendor hook JSON. Protocol v1 on the socket is
/// `AgentEvent` only — do not add another field alias without a mapper test.
public struct AgentHookPayload: Decodable, Sendable {
    public var sessionId: String
    public var transcriptPath: String?
    public var cwd: String
    public var workspaceRoot: String?
    public var hookEventName: String
    public var turnId: String?
    public var promptId: String?
    public var approvalsReviewer: String?
    public var prompt: String?
    public var source: String?
    public var reason: String?
    public var toolName: String?
    public var toolCallId: String?
    public var toolInput: JSONValue?
    public var agentId: String?
    public var agentType: String?
    public var parentSessionId: String?
    public var description: String?
    public var lastAssistantMessage: String?
    public var notificationType: String?
    public var notificationMessage: String?
    public var error: String?
    public var timestamp: Date?
    /// Antigravity PreInvocation sequence. 0 is the first model call.
    public var invocationNum: Int?

    private struct NestedToolCall: Decodable {
        var name: String?
        var args: JSONValue?
    }

    /// Field names differ per vendor: Grok and Antigravity use camelCase;
    /// Codex, Claude Code, Gemini CLI, and Cursor use snake_case; OpenCode
    /// adds `subagent_*`. Each field lists its aliases in priority order.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: AnyCodingKey.self)
        guard let sessionId = values.first(String.self, "sessionId", "session_id", "conversationId", "conversation_id")
        else {
            throw DecodingError.keyNotFound(
                AnyCodingKey("session_id"),
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing session id")
            )
        }
        self.sessionId = sessionId
        transcriptPath = values.first(String.self, "transcriptPath", "transcript_path")
        workspaceRoot = values.first(String.self, "workspaceRoot", "workspace_root")
        // A present empty cwd (Cursor sends "") must not block the workspace fallbacks.
        cwd = values.first(String.self, "cwd")?.nonEmpty
            ?? workspaceRoot?.nonEmpty
            ?? ["workspace_roots", "workspacePaths"].lazy
            .compactMap { values.first([String].self, $0)?.lazy.compactMap(\.nonEmpty).first }
            .first
            ?? ""
        // Antigravity omits hookEventName; the relay fills it from --event.
        hookEventName = values.first(String.self, "hookEventName", "hook_event_name") ?? ""
        turnId = values.first(String.self, "turnId", "turn_id")
        promptId = values.first(String.self, "promptId")
        approvalsReviewer = values.first(String.self, "approvalsReviewer", "approvals_reviewer")
        prompt = values.first(String.self, "prompt")
        source = values.first(String.self, "source")
        reason = values.first(String.self, "reason", "status", "terminationReason")
        let toolCall = values.first(NestedToolCall.self, "toolCall")
        toolName = values.first(String.self, "toolName", "tool_name") ?? toolCall?.name
        toolCallId = ["toolUseId", "toolCallId", "tool_use_id", "tool_call_id"].lazy
            .compactMap { values.first(String.self, $0)?.nonEmpty }
            .first
        toolInput = values.first(JSONValue.self, "toolInput", "tool_input") ?? toolCall?.args
        invocationNum = values.first(Int.self, "invocationNum")
        agentId = values.first(String.self, "agentId", "agent_id", "subagent_id")
        agentType = values.first(String.self, "agentType", "agent_type", "subagentType", "subagent_type")
        parentSessionId = values.first(String.self, "parentSessionId", "parent_session_id", "parent_conversation_id")
        description = values.first(String.self, "description")
        lastAssistantMessage = values.first(
            String.self,
            "lastAssistantMessage", "last_assistant_message", "promptResponse", "prompt_response"
        )
        notificationType = values.first(String.self, "notificationType", "notification_type")
        notificationMessage = values.first(String.self, "message")
        // OpenCode and others emit error as {"message":"..."}.
        error = values.decodeFlexibleStringIfPresent(forKey: AnyCodingKey("error"))
            ?? values.decodeFlexibleStringIfPresent(forKey: AnyCodingKey("error_message"))
        timestamp = values.decodeFlexibleDateIfPresent(
            forKeys: ["timestamp", "createdAt", "created_at"].map(AnyCodingKey.init)
        )
    }
}
