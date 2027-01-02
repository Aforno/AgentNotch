import Foundation

/// Agents with installable hooks. Case order is the order Setup and Settings list them.
enum AgentProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex
    case claudeCode = "claude-code"
    case grok
    case antigravity
    case openCode = "opencode"
    case geminiCLI = "gemini-cli"

    /// Older desktop sessions and their embedded events used a separate provider.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        guard let provider = Self(hookName: name) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown provider \(name)")
        }
        self = provider
    }

    init?(hookName: String) {
        self.init(rawValue: hookName == "cursor" ? "grok" : hookName)
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude"
        case .grok: "Grok Build"
        case .antigravity: "Antigravity"
        case .openCode: "OpenCode"
        case .geminiCLI: "Gemini CLI (legacy)"
        }
    }

    /// Providers whose hooks accept a decision written back from the notch.
    var canAnswer: Bool { self == .codex || self == .claudeCode || self == .openCode }

    /// Session IDs are `provider:nativeId`; subagents append `:agentId`.
    func sessionID(_ native: String) -> String { "\(rawValue):\(native)" }
}

enum AgentState: String, Codable, CaseIterable, Sendable {
    case starting, thinking, running, executingTool, editing, waitingForUser
    /// Cold-start uncertainty: active when the app quit, unverified since.
    case unknown
    case completed, failed

    var isTerminal: Bool { self == .completed || self == .failed }
    var isActive: Bool { !isTerminal }
    var needsAttention: Bool { self == .waitingForUser || self == .failed }

    var displayName: String {
        switch self {
        case .starting: "Starting"
        case .thinking: "Thinking"
        case .running: "Running"
        case .executingTool: "Using tool"
        case .editing: "Editing"
        case .waitingForUser: "Needs attention"
        case .unknown: "Reconnecting"
        case .completed: "Completed"
        case .failed: "Failed"
        }
    }
}

enum StepStatus: String, Codable, Sendable {
    case pending, inProgress, completed, failed, blocked
}

struct AgentStep: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var status: StepStatus
}

struct AgentPlan: Codable, Hashable, Sendable {
    var title: String?
    var explanation: String?
    var steps: [AgentStep]
    var updatedAt: Date

    var completedCount: Int { steps.count { $0.status == .completed } }
}

enum WorkflowStatus: String, Codable, Sendable {
    case pending, running, waiting, completed, failed, blocked

    var isActive: Bool { self == .pending || self == .running || self == .waiting }
}

struct AgentWorkflow: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var status: WorkflowStatus
    var steps: [AgentStep]
    var updatedAt: Date
}

/// A partial workflow mutation; nil fields keep the stored value.
struct WorkflowUpdate: Codable, Hashable, Sendable {
    var id: String
    var title: String?
    var status: WorkflowStatus?
    var steps: [AgentStep]?
}

struct PromptOption: Codable, Hashable, Identifiable, Sendable {
    var id: String { label }
    var label: String
}

/// One Claude AskUserQuestion entry. Answers are keyed by the original text.
struct PromptQuestion: Codable, Hashable, Identifiable, Sendable {
    var id: String { text }
    var text: String
    var header: String?
    var options: [PromptOption]
    var allowsMultiple: Bool
}

/// What a blocked hook is asking. Each case fixes the answers the provider honors.
enum PromptKind: Codable, Hashable, Sendable {
    /// Allow or deny a tool call; `detail` is the command, file, or tool.
    case permission(detail: String?)
    /// Claude ExitPlanMode: approve or reject the plan.
    case plan(String?)
    /// Claude AskUserQuestion: deny or submit answers.
    case questions([PromptQuestion])
    /// Claude elicitation: decline or cancel.
    case elicitation
}

/// A prompt a hook process is blocked on, matched to its connection by `id`.
struct PendingReply: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var kind: PromptKind
    var createdAt = Date()

    init(id: UUID = UUID(), title: String, kind: PromptKind, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.kind = kind
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        kind = try container.decode(PromptKind.self, forKey: .kind)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

enum ReplyDecision: Hashable, Sendable {
    case allow
    case deny
    case cancel
    case answers([String: [String]])

    var summary: String {
        switch self {
        case .allow: "Allowed"
        case .deny: "Denied"
        case .cancel: "Cancelled"
        case .answers: "Answered"
        }
    }
}

/// Best-effort context for returning the user to the app that launched an agent.
struct AgentOrigin: Codable, Hashable, Sendable {
    var bundleIdentifier: String?
    var processIdentifier: Int32?
    var processStartedAt: Date?
    var terminalProgram: String?
    var terminalSessionIdentifier: String?
    var tmuxPane: String?
    var tmuxSocket: String?
    var kittyListenOn: String?
    var tty: String?

    /// True while the recorded PID still names the process we saw start.
    var isRunning: Bool {
        guard let pid = processIdentifier, kill(pid, 0) == 0 else { return false }
        guard let recorded = processStartedAt else { return true }
        return ProcessInfoReader.startedAt(pid).map { abs($0.timeIntervalSince(recorded)) < 0.001 } ?? false
    }

    var isTerminalEmulator: Bool {
        terminalProgram.map { Self.terminalPrograms[$0.lowercased()] != nil } == true
            || bundleIdentifier.map(Self.terminalPrograms.values.contains) == true
    }

    /// TERM_PROGRAM values of terminal emulators and their bundle IDs.
    static let terminalPrograms = [
        "apple_terminal": "com.apple.Terminal",
        "iterm.app": "com.googlecode.iterm2",
        "ghostty": "com.mitchellh.ghostty",
        "warpterminal": "dev.warp.Warp-Stable",
        "wezterm": "com.github.wez.wezterm",
        "kitty": "net.kovidgoyal.kitty",
        "alacritty": "org.alacritty",
        "hyper": "co.zeit.hyper",
        "tabby": "org.tabby",
    ]
}

/// One normalized lifecycle signal. The reducer and the Activity timeline read it.
struct AgentEvent: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var sessionId: String
    var provider: AgentProvider
    /// The provider hook behind the event; nil for app-synthesized events.
    var hook: HookEventName?
    var state: AgentState
    var activity: String
    var timestamp = Date()
    var task: String?
    /// The task is the provider's own session title (Codex index), not a prompt.
    var officialTitle = false
    var cwd: String?
    var file: String?
    var tool: String?
    var toolCallID: String?
    var applicationURL: URL?
    var promptId: String?
    var origin: AgentOrigin?
    var parentSessionId: String?
    var agentRole: String?
    var plan: AgentPlan?
    var workflow: WorkflowUpdate?
    var pendingReply: PendingReply?
}

extension String {
    /// Whitespace-only strings are absent for hook fields, titles, and paths.
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The first line, truncated with an ellipsis past `limit` characters.
    func concise(_ limit: Int = 90) -> String {
        let line = split(whereSeparator: \.isNewline).first.map(String.init)?.nonEmpty ?? ""
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }
}
