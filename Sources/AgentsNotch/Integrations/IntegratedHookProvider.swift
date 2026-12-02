import AgentsNotchCore
import Foundation

/// Providers with installable observer hooks and their configuration.
/// Case order is the order Setup and Settings list them.
enum IntegratedHookProvider: String, CaseIterable, Sendable {
    case codex
    case claudeCode = "claude-code"
    case grok
    case geminiCLI = "gemini-cli"
    case antigravity
    case openCode = "opencode"
    case cursor

    var provider: AgentProvider { AgentProvider(rawValue: rawValue) }

    init?(provider: AgentProvider) {
        self.init(rawValue: provider.rawValue)
    }

    func timeout(for eventName: String) -> HookTimeout {
        switch self {
        case .codex:
            eventName == "SessionEnd" || eventName == "Interrupt" ? .seconds(3) : .seconds(5)
        case .geminiCLI:
            .milliseconds(5_000)
        case .claudeCode, .grok, .openCode, .antigravity, .cursor:
            .seconds(5)
        }
    }

    var eventNames: [String] {
        switch self {
        case .codex:
            [
                "SessionStart",
                "UserPromptSubmit",
                "PreToolUse",
                "PostToolUse",
                "PermissionRequest",
                "Stop",
                "Interrupt",
                "SessionEnd",
                "SubagentStart",
                "SubagentStop",
            ]
        case .claudeCode:
            [
                "SessionStart",
                "UserPromptSubmit",
                "PreToolUse",
                "PostToolUse",
                "PostToolUseFailure",
                "PermissionRequest",
                "PermissionDenied",
                "Notification",
                "Elicitation",
                "ElicitationResult",
                "Stop",
                "StopFailure",
                "SessionEnd",
                "SubagentStart",
                "SubagentStop",
            ]
        case .grok:
            [
                "SessionStart",
                "UserPromptSubmit",
                "PreToolUse",
                "PostToolUse",
                "PostToolUseFailure",
                "PermissionDenied",
                "Notification",
                "Stop",
                "StopFailure",
                "StopCancelled",
                "SessionEnd",
                "SubagentStart",
                "SubagentStop",
            ]
        case .geminiCLI:
            ["SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd"]
        case .antigravity:
            // PreToolUse is a gating hook: `{}` is an unknown decision and
            // denies the tool. Observe completions via PostToolUse instead.
            ["PreInvocation", "PostToolUse", "Stop"]
        case .cursor:
            ["sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse", "postToolUseFailure", "stop", "sessionEnd"]
        case .openCode:
            []
        }
    }

    func hooksURL(homeDirectoryURL: URL) -> URL {
        switch self {
        case .codex:
            homeDirectoryURL
                .appendingPathComponent(".codex", isDirectory: true)
                .appendingPathComponent("hooks.json")
        case .claudeCode:
            homeDirectoryURL
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("settings.json")
        case .grok:
            homeDirectoryURL
                .appendingPathComponent(".grok/hooks", isDirectory: true)
                .appendingPathComponent("agentnotch.json")
        case .geminiCLI:
            homeDirectoryURL
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("settings.json")
        case .antigravity:
            homeDirectoryURL
                .appendingPathComponent(".gemini/config", isDirectory: true)
                .appendingPathComponent("hooks.json")
        case .openCode:
            homeDirectoryURL
                .appendingPathComponent(".config/opencode/plugins", isDirectory: true)
                .appendingPathComponent("agentnotch.js")
        case .cursor:
            homeDirectoryURL
                .appendingPathComponent(".cursor", isDirectory: true)
                .appendingPathComponent("hooks.json")
        }
    }

    func makeStrategy(homeDirectoryURL: URL) -> any HookInstallStrategy {
        switch self {
        case .cursor:
            CursorHooksInstall(profile: self, homeDirectoryURL: homeDirectoryURL)
        case .antigravity:
            AntigravityHooksInstall(profile: self, homeDirectoryURL: homeDirectoryURL)
        case .openCode:
            OpenCodePluginInstall(homeDirectoryURL: homeDirectoryURL)
        case .codex, .claudeCode, .grok, .geminiCLI:
            GroupedHooksInstall(profile: self, homeDirectoryURL: homeDirectoryURL)
        }
    }
}
