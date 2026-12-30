import AgentsNotchCore
import CoreFoundation
import Foundation
import os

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
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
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

    /// Non-throwing decode via `JSONSerialization`, avoiding exception-driven `Codable` trials.
    static func decode(from data: Data) -> JSONValue? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return from(foundation: object)
    }

    static func from(foundation object: Any) -> JSONValue {
        switch object {
        case is NSNull: .null
        case let string as String: .string(string)
        case let number as NSNumber:
            CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        case let dict as [String: Any]: .object(dict.mapValues(from(foundation:)))
        case let array as [Any]: .array(array.map(from(foundation:)))
        default: .null
        }
    }

    /// The Foundation form, for `JSONSerialization` output.
    var foundationObject: Any? {
        switch self {
        case let .string(value): value
        case let .number(value): value
        case let .bool(value): value
        case let .object(object): object.mapValues { $0.foundationObject ?? NSNull() }
        case let .array(array): array.map { $0.foundationObject ?? NSNull() }
        case .null: NSNull()
        }
    }

    subscript(key: String) -> JSONValue? {
        guard case let .object(object) = self else { return nil }
        return object[key]
    }

    var string: String? { if case let .string(v) = self { v } else { nil } }
    var array: [JSONValue]? { if case let .array(v) = self { v } else { nil } }
    var bool: Bool? { if case let .bool(v) = self { v } else { nil } }

    /// The first of `keys` holding a string.
    func string(_ keys: String...) -> String? { keys.lazy.compactMap { self[$0]?.string }.first }
}

/// Vendor hook JSON. Grok and Antigravity use camelCase; Codex, Claude, Gemini,
/// and Cursor use snake_case; each field lists its aliases in priority order.
struct HookPayload: Sendable {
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

    /// Keys inspected on ordinary tool calls; skips converting huge `content`/`edits` blobs into `JSONValue`.
    private static let knownToolInputKeys: [String] = [
        "file_path", "filePath", "path", "command", "CommandLine", "command_line",
        "TargetFile", "target_file", "AbsolutePath", "absolute_path", "Reason", "reason",
        "plan", "allowedPrompts", "questions", "workflow_id", "id", "objective", "status",
        "title", "explanation",
    ]

    /// Fast non-throwing decode using a single `JSONSerialization` pass. Also returns
    /// any top-level event name when the payload cannot decode (for drift reports).
    static func decode(from data: Data) -> (payload: HookPayload?, rawEvent: String?) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        let rawEvent = firstString(in: root, "hook_event_name", "hookEventName")?.nonEmpty
        guard let sessionId = firstString(in: root, "sessionId", "session_id", "conversationId", "conversation_id") else {
            return (nil, rawEvent)
        }
        let workspaceRoot = firstString(in: root, "workspaceRoot", "workspace_root")
        let cwd = firstString(in: root, "cwd")?.nonEmpty ?? workspaceRoot?.nonEmpty
            ?? firstStringArray(in: root, "workspace_roots", "workspacePaths")?.lazy.compactMap(\.nonEmpty).first
        let toolCall = root["toolCall"] as? [String: Any]
        let toolName = firstString(in: root, "toolName", "tool_name") ?? (toolCall?["name"] as? String)
        let rawToolInput = root["toolInput"] ?? root["tool_input"] ?? toolCall?["args"]
        let rawError = root["error"] ?? root["error_message"]
        let error = (rawError as? String) ?? (rawError as? [String: Any]).flatMap { firstString(in: $0, "message", "error") }
        let timestamp = firstString(in: root, "timestamp", "createdAt", "created_at").flatMap(Self.date)
            ?? firstDouble(in: root, "timestamp", "createdAt", "created_at")
            .map { Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1_000 : $0) }
        return (HookPayload(
            sessionId: sessionId, cwd: cwd, workspaceRoot: workspaceRoot,
            hookEventName: firstString(in: root, "hookEventName", "hook_event_name") ?? "",
            transcriptPath: firstString(in: root, "transcriptPath", "transcript_path"),
            turnId: firstString(in: root, "turnId", "turn_id"),
            promptId: firstString(in: root, "promptId"),
            approvalsReviewer: firstString(in: root, "approvalsReviewer", "approvals_reviewer"),
            prompt: firstString(in: root, "prompt"), source: firstString(in: root, "source"),
            reason: firstString(in: root, "reason", "status", "terminationReason"),
            toolCallID: firstString(in: root, "toolUseId", "toolCallId", "tool_use_id", "tool_call_id")?.nonEmpty,
            toolName: toolName, toolInput: rawToolInput.map { decodeToolInput($0, toolName: toolName) },
            agentId: firstString(in: root, "agentId", "agent_id", "subagent_id")?.nonEmpty,
            agentType: firstString(in: root, "agentType", "agent_type", "subagentType", "subagent_type")?.nonEmpty,
            parentSessionId: firstString(in: root, "parentSessionId", "parent_session_id", "parent_conversation_id")?.nonEmpty,
            description: firstString(in: root, "description")?.nonEmpty,
            lastAssistantMessage: firstString(in: root, "lastAssistantMessage", "last_assistant_message", "promptResponse", "prompt_response"),
            notificationType: firstString(in: root, "notificationType", "notification_type"),
            message: firstString(in: root, "message"), error: error,
            timestamp: timestamp, invocationNum: firstInt(in: root, "invocationNum")
        ), rawEvent)
    }

    private static func decodeToolInput(_ raw: Any, toolName: String?) -> JSONValue {
        guard let dict = raw as? [String: Any] else { return JSONValue.from(foundation: raw) }
        // Only AskUserQuestion and ExitPlanMode echo the full object back via `updatedInput`.
        let tool = HookMapper.toolID(toolName)
        if tool == "askuserquestion" || tool == "exitplanmode" { return JSONValue.from(foundation: dict) }
        var filtered: [String: JSONValue] = [:]
        filtered.reserveCapacity(4)
        for key in knownToolInputKeys { if let value = dict[key] { filtered[key] = JSONValue.from(foundation: value) } }
        return .object(filtered)
    }

    private static func firstString(in dict: [String: Any], _ keys: String...) -> String? {
        for key in keys { if let value = dict[key] as? String { return value } }
        return nil
    }
    private static func firstStringArray(in dict: [String: Any], _ keys: String...) -> [String]? {
        for key in keys { if let value = dict[key] as? [String] { return value } }
        return nil
    }
    private static func firstDouble(in dict: [String: Any], _ keys: String...) -> Double? {
        for key in keys { if let n = dict[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue } }
        return nil
    }
    private static func firstInt(in dict: [String: Any], _ keys: String...) -> Int? {
        for key in keys {
            if let n = dict[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), floor(n.doubleValue) == n.doubleValue {
                return n.intValue
            }
        }
        return nil
    }

    /// Scans only top-level JSON keys (skipping nested containers in O(N) bytes) to peek event & tool names.
    static func peekEventAndTool(in data: Data) -> (event: String?, toolName: String?, hasToolCall: Bool) {
        data.withUnsafeBytes { raw -> (String?, String?, Bool) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var idx = 0
            func skipWS() {
                while idx < bytes.count,
                      bytes[idx] == 0x20 || bytes[idx] == 0x09 || bytes[idx] == 0x0A || bytes[idx] == 0x0D { idx += 1 }
            }
            func scanString() -> (start: Int, end: Int, escaped: Bool)? {
                guard idx < bytes.count, bytes[idx] == 0x22 else { return nil }
                let start = idx; idx += 1; var escaped = false
                while idx < bytes.count {
                    if bytes[idx] == 0x5C { escaped = true; guard idx + 1 < bytes.count else { return nil }; idx += 2; continue }
                    if bytes[idx] == 0x22 { idx += 1; return (start, idx, escaped) }
                    idx += 1
                }
                return nil
            }
            func decodeStr(_ span: (start: Int, end: Int, escaped: Bool)) -> String? {
                span.escaped ? (try? JSONDecoder().decode(String.self, from: Data(bytes[span.start..<span.end])))
                    : String(decoding: bytes[(span.start + 1)..<(span.end - 1)], as: UTF8.self)
            }
            func skipValue() -> Bool {
                skipWS(); guard idx < bytes.count else { return false }
                let b = bytes[idx]
                if b == 0x22 { return scanString() != nil }
                if b == 0x7B || b == 0x5B {
                    var depth = 0
                    while idx < bytes.count {
                        let c = bytes[idx]
                        if c == 0x22 { guard scanString() != nil else { return false }; continue }
                        if c == 0x7B || c == 0x5B { depth += 1 }
                        else if c == 0x7D || c == 0x5D { depth -= 1; if depth == 0 { idx += 1; return true } }
                        idx += 1
                    }
                    return false
                }
                while idx < bytes.count, bytes[idx] != 0x2C && bytes[idx] != 0x7D && bytes[idx] != 0x5D && bytes[idx] > 0x20 { idx += 1 }
                return true
            }
            skipWS(); guard idx < bytes.count, bytes[idx] == 0x7B else { return (nil, nil, false) }
            idx += 1
            var camelEvent: String?; var snakeEvent: String?; var camelTool: String?; var snakeTool: String?; var hasToolCall = false
            while idx < bytes.count {
                skipWS(); if idx >= bytes.count || bytes[idx] == 0x7D { break }
                guard let keySpan = scanString(), let key = decodeStr(keySpan) else { break }
                skipWS(); guard idx < bytes.count, bytes[idx] == 0x3A else { break }; idx += 1; skipWS()
                switch key {
                case "hookEventName", "hook_event_name", "toolName", "tool_name":
                    if idx < bytes.count, bytes[idx] == 0x22 {
                        guard let valSpan = scanString() else { break }
                        if let val = decodeStr(valSpan) {
                            if key == "hookEventName" { camelEvent = val } else if key == "hook_event_name" { snakeEvent = val }
                            else if key == "toolName" { camelTool = val } else { snakeTool = val }
                        }
                    } else if !skipValue() { break }
                case "toolCall":
                    hasToolCall = true; if !skipValue() { break }
                default:
                    if !skipValue() { break }
                }
                skipWS(); if idx < bytes.count, bytes[idx] == 0x2C { idx += 1 } else { break }
            }
            return (camelEvent ?? snakeEvent, camelTool ?? snakeTool, hasToolCall)
        }
    }

    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    fileprivate struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue _: Int) { nil }
    }
}

extension HookPayload: Decodable {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        guard let sessionId = values.first(String.self, "sessionId", "session_id", "conversationId", "conversation_id")
        else { throw DecodingError.keyNotFound(Key("session_id"), .init(codingPath: [], debugDescription: "No session id")) }
        self.sessionId = sessionId
        workspaceRoot = values.first(String.self, "workspaceRoot", "workspace_root")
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
        let errorValue = values.first(JSONValue.self, "error", "error_message")
        error = errorValue?.string ?? errorValue?.string("message", "error")
        timestamp = values.first(String.self, "timestamp", "createdAt", "created_at").flatMap(Self.date)
            ?? values.first(Double.self, "timestamp", "createdAt", "created_at")
            .map { Date(timeIntervalSince1970: $0 > 10_000_000_000 ? $0 / 1_000 : $0) }
    }
}

extension HookMapper {
    private static let warmedDirectories = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Warms `ProjectIdentity.name(of:)` off `@MainActor` once per seen working directory.
    static func warmProjectIdentity(for cwd: String?) {
        guard let cwd = cwd?.nonEmpty else { return }
        let unseen = warmedDirectories.withLock { seen -> Bool in
            if seen.count >= 256 { seen.removeAll(keepingCapacity: true) }
            return seen.insert(cwd).inserted
        }
        if unseen { _ = ProjectIdentity.name(of: cwd) }
    }

    /// Fast check (no `ProviderContext` disk I/O) for whether a request could hold the socket for a user answer.
    static func mayHold(_ request: HookRequest) -> Bool {
        guard request.answer, request.event != HookRequest.probeEvent else { return false }
        let named = request.provider.map { AgentProvider(rawValue: $0.lowercased()) } ?? .codex
        if request.environment["GROK_HOOK_EVENT"] != nil,
           request.provider == nil || named == .claudeCode || named == .cursor { return false }
        guard let provider = named, provider.canAnswer else { return false }
        let peek = HookPayload.peekEventAndTool(in: request.payload)
        let eventName = peek.event?.nonEmpty ?? request.event?.nonEmpty ?? ""
        switch HookEventName(alias: eventName) {
        case .permissionRequest: return true
        case .elicitation: return provider == .claudeCode
        case .preToolUse:
            guard provider == .claudeCode else { return false }
            if let tool = peek.toolName?.nonEmpty { return ["askuserquestion", "exitplanmode"].contains(toolID(tool)) }
            return peek.hasToolCall
        default: return false
        }
    }

    /// Captures parent-PID origin in microseconds while any short-lived `$SHELL -c` wrapper is still alive.
    static func captureOrigin(for request: HookRequest) -> AgentOrigin? {
        ProcessInfoReader.origin(parentPID: request.parentPID, environment: request.environment)
    }
}

private extension KeyedDecodingContainer {
    func first<T: Decodable>(_ type: T.Type, _ keys: String...) -> T? {
        keys.lazy.compactMap { key in Key(stringValue: key).flatMap { try? self.decodeIfPresent(type, forKey: $0) } }.first
    }
}

/// Lowercased with dashes as underscores, for matching vendor enum strings.
func normalized(_ value: String?) -> String? { value?.replacingOccurrences(of: "-", with: "_").lowercased() }
