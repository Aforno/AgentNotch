import Foundation

/// The on-disk shape of a provider's hook configuration.
enum HookLayout {
    /// `hooks.<Event> = [{matcher?, hooks: [handler]}]` (Codex, Claude, Grok, Gemini).
    case grouped
    /// `hooks.<event> = [handler]` plus `version: 1` (Grok Build desktop).
    case flat
    /// `agentnotch.<Event> = [handler]`; PostToolUse uses matcher groups (Antigravity).
    case named
    /// A generated JS plugin that pipes events into the relay (OpenCode).
    case plugin
}

/// Where and how one provider's hooks are installed.
struct HookSpec {
    /// Config file, relative to the home directory.
    let path: String
    let layout: HookLayout
    let events: [String]
    /// Shown while hooks are installed but no event has proven them live.
    var trustInstructions: String?
    /// Retains the desktop wire name so the TUI's compatibility callbacks are identifiable.
    var relayLabel: String?
}

extension AgentProvider {
    var hooks: HookSpec {
        switch self {
        case .codex:
            HookSpec(path: ".codex/hooks.json", layout: .grouped, events: [
                "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop",
                "Interrupt", "SessionEnd", "SubagentStart", "SubagentStop",
            ], trustInstructions: "Open /hooks in Codex once to review and trust the installed lifecycle hooks.")
        case .claudeCode:
            HookSpec(path: ".claude/settings.json", layout: .grouped, events: [
                "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
                "PermissionDenied", "Notification", "Elicitation", "ElicitationResult", "Stop", "StopFailure",
                "Interrupt", "SessionEnd", "SubagentStart", "SubagentStop",
            ])
        case .grok:
            HookSpec(path: ".grok/hooks/agentnotch.json", layout: .grouped, events: [
                "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied",
                "Notification", "Stop", "StopFailure", "StopCancelled", "SessionEnd", "SubagentStart", "SubagentStop",
            ])
        case .geminiCLI:
            HookSpec(path: ".gemini/settings.json", layout: .grouped, events: [
                "SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd",
            ])
        // PreToolUse gates tools there: `{}` is an unknown decision and denies the call.
        case .antigravity:
            HookSpec(path: ".gemini/config/hooks.json", layout: .named, events: ["PreInvocation", "PostToolUse", "Stop"],
                     trustInstructions: "Restart Antigravity after installing, then start a new conversation.")
        case .openCode:
            HookSpec(path: ".config/opencode/plugins/agentnotch.js", layout: .plugin, events: [],
                     trustInstructions: "Restart OpenCode after installing the plugin, then start a new session.")
        }
    }

    /// The desktop app and Terminal UI use different hook formats and relay labels.
    var hookSpecs: [HookSpec] {
        guard self == .grok else { return [hooks] }
        return [hooks, HookSpec(path: ".cursor/hooks.json", layout: .flat, events: [
            "sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse", "postToolUseFailure",
            "subagentStart", "subagentStop", "stop", "sessionEnd",
        ], relayLabel: "cursor")]
    }

    func hooksURL(home: URL) -> URL { home.appendingPathComponent(hooks.path) }

    /// Top-level config directory used to detect whether the provider is present on this Mac.
    var configDirectory: String {
        switch self {
        case .codex: ".codex"
        case .claudeCode: ".claude"
        case .grok: ".grok"
        case .geminiCLI: ".gemini"
        case .antigravity: ".gemini/config"
        case .openCode: ".config/opencode"
        }
    }
}
