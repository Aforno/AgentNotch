import Foundation

/// Canonical hook lifecycle names plus the aliases each vendor emits.
enum HookEventName: String, Codable, Sendable {
    case sessionStart = "SessionStart"
    case userPromptSubmit = "UserPromptSubmit"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case postToolUseFailure = "PostToolUseFailure"
    case permissionRequest = "PermissionRequest"
    case permissionDenied = "PermissionDenied"
    case elicitation = "Elicitation"
    case elicitationResult = "ElicitationResult"
    case notification = "Notification"
    case stop = "Stop"
    case stopFailure = "StopFailure"
    /// A turn ended without a genuine completion (Grok StopCancelled, Codex Interrupt).
    case stopCancelled = "StopCancelled"
    case sessionEnd = "SessionEnd"
    case subagentStart = "SubagentStart"
    case subagentStop = "SubagentStop"

    init?(alias: String) {
        let key = alias.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "").lowercased()
        let aliases: [String: Self] = [
            "beforesubmitprompt": .userPromptSubmit, "beforeagent": .userPromptSubmit,
            "preinvocation": .userPromptSubmit, "beforetool": .preToolUse, "aftertool": .postToolUse,
            "afteragent": .stop, "interrupt": .stopCancelled, "subagentend": .subagentStop,
        ]
        guard let name = aliases[key] ?? Self.allNames[key] else { return nil }
        self = name
    }

    var isTurnEnd: Bool { self == .stop || self == .stopFailure || self == .stopCancelled }

    private static let allNames: [String: Self] = Dictionary(uniqueKeysWithValues: [
        Self.sessionStart, .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure,
        .permissionRequest, .permissionDenied, .elicitation, .elicitationResult, .notification,
        .stop, .stopFailure, .stopCancelled, .sessionEnd, .subagentStart, .subagentStop,
    ].map { ($0.rawValue.lowercased(), $0) })
}

/// Any JSON value, for tool inputs whose shape depends on the tool.
enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    subscript(key: String) -> JSONValue? {
        guard case let .object(object) = self else { return nil }
        return object[key]
    }

    var string: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var array: [JSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var bool: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    /// The first of `keys` holding a string.
    func string(_ keys: String...) -> String? {
        keys.lazy.compactMap { self[$0]?.string }.first
    }
}

/// Vendor hook JSON. Grok and Antigravity use camelCase; Codex, Claude, Gemini,
/// and Cursor use snake_case; each field lists its aliases in priority order.
struct HookPayload: Decodable, Sendable {
    var sessionId: String
    var cwd: String?
    var workspaceRoot: String?
    var hookEventName: String
    var transcriptPath: String?
    var turnId: String?
    var promptId: String?
    var approvalsReviewer: String?
    var prompt: String?
    var source: String?
    var reason: String?
    var toolCallID: String?
    var toolName: String?
    var toolInput: JSONValue?
    var agentId: String?
    var agentType: String?
    var parentSessionId: String?
    var description: String?
    var lastAssistantMessage: String?
    var notificationType: String?
    var message: String?
    var error: String?
    var timestamp: Date?
    /// Antigravity PreInvocation sequence; 0 is the first model call.
    var invocationNum: Int?

    var hook: HookEventName? { HookEventName(alias: hookEventName) }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        guard let sessionId = values.first(String.self, "sessionId", "session_id", "conversationId", "conversation_id")
        else { throw DecodingError.keyNotFound(Key("session_id"), .init(codingPath: [], debugDescription: "No session id")) }
        self.sessionId = sessionId
        workspaceRoot = values.first(String.self, "workspaceRoot", "workspace_root")
        // Cursor sends an empty cwd next to its workspace roots.
        cwd = values.first(String.self, "cwd")?.nonEmpty ?? workspaceRoot?.nonEmpty
            ?? values.first([String].self, "workspace_roots", "workspacePaths")?.lazy.compactMap(\.nonEmpty).first
        hookEventName = values.first(String.self, "hookEventName", "hook_event_name") ?? ""
        transcriptPath = values.first(String.self, "transcriptPath", "transcript_path")
        turnId = values.first(String.self, "turnId", "turn_id")
        promptId = values.first(String.self, "promptId")
        approvalsReviewer = values.first(String.self, "approvalsReviewer", "approvals_reviewer")
        prompt = values.first(String.self, "prompt")
        source = values.first(String.self, "source")
        reason = values.first(String.self, "reason", "status", "terminationReason")
        let toolCall = values.first(JSONValue.self, "toolCall")
        toolCallID = values.first(String.self, "toolUseId", "toolCallId", "tool_use_id", "tool_call_id")?.nonEmpty
        toolName = values.first(String.self, "toolName", "tool_name") ?? toolCall?["name"]?.string
        toolInput = values.first(JSONValue.self, "toolInput", "tool_input") ?? toolCall?["args"]
        invocationNum = values.first(Int.self, "invocationNum")
        agentId = values.first(String.self, "agentId", "agent_id", "subagent_id")?.nonEmpty
        agentType = values.first(String.self, "agentType", "agent_type", "subagentType", "subagent_type")?.nonEmpty
        parentSessionId = values.first(String.self, "parentSessionId", "parent_session_id", "parent_conversation_id")?.nonEmpty
        description = values.first(String.self, "description")?.nonEmpty
        lastAssistantMessage = values.first(
            String.self, "lastAssistantMessage", "last_assistant_message", "promptResponse", "prompt_response"
        )
        notificationType = values.first(String.self, "notificationType", "notification_type")
        message = values.first(String.self, "message")
        // OpenCode and others nest errors as {"message": "..."}.
        let errorValue = values.first(JSONValue.self, "error", "error_message")
        error = errorValue?.string ?? errorValue?.string("message", "error")
        timestamp = values.first(String.self, "timestamp", "createdAt", "created_at").flatMap(Self.date)
            ?? values.first(Double.self, "timestamp", "createdAt", "created_at")
            .map { Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1_000 : $0) }
    }

    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue _: Int) { nil }
    }
}

private extension KeyedDecodingContainer {
    /// The first key holding a `T`; missing, null, and mistyped aliases are skipped.
    func first<T: Decodable>(_ type: T.Type, _ keys: String...) -> T? {
        keys.lazy.compactMap { key in
            Key(stringValue: key).flatMap { try? self.decodeIfPresent(type, forKey: $0) }
        }.first
    }
}

/// Lowercased with dashes as underscores, for matching vendor enum strings.
func normalized(_ value: String?) -> String? {
    value?.replacingOccurrences(of: "-", with: "_").lowercased()
}

extension JSONValue {
    /// The Foundation form, for `JSONSerialization` output.
    var foundationObject: Any? {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
}
