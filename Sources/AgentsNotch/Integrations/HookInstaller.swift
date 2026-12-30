import AgentsNotchCore
import Darwin
import Foundation
import os

/// The on-disk shape of a provider's hook configuration.
enum HookLayout {
    /// `hooks.<Event> = [{matcher?, hooks: [handler]}]` (Codex, Claude, Grok, Gemini).
    case grouped
    /// `hooks.<event> = [handler]` plus `version: 1` (Cursor).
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
                "SessionEnd", "SubagentStart", "SubagentStop",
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
        case .cursor:
            HookSpec(path: ".cursor/hooks.json", layout: .flat, events: [
                "sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse", "postToolUseFailure", "stop", "sessionEnd",
            ])
        }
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
        case .cursor: ".cursor"
        }
    }
}

/// Writes and removes Agent Notch's hooks. Every handler whose command runs the
/// installed relay is ours; installing strips ours and adds the current set, so
/// updates, answer-mode changes, and retired events all take the same path.
/// An actor so the shared relay binary and config files are never written concurrently.
actor HookInstaller {
    enum Failure: LocalizedError {
        case relayMissing
        case notJSONObject(String)
        case foreignPlugin(String)
        case changed(String)

        var errorDescription: String? {
            switch self {
            case .relayMissing: "The bundled agent relay could not be found. Launch the packaged Agent Notch app."
            case let .notJSONObject(path): "\(path) has an unexpected hook configuration format."
            case let .changed(path): "Settings changed while updating \(path). Try again."
            case let .foreignPlugin(path): "Agent Notch will not replace the existing OpenCode plugin at \(path)."
            }
        }
    }

    let home: URL
    let bundledRelay: URL?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         bundledRelay: URL? = Bundle.main.resourceURL?.appendingPathComponent("bin/agentnotch-hook")) {
        self.home = home
        self.bundledRelay = bundledRelay
    }

    nonisolated var relay: URL { home.appendingPathComponent(".agentnotch/bin/agentnotch-hook") }

    /// True when the provider's config directory already exists on disk.
    nonisolated func isDetected(_ provider: AgentProvider) -> Bool {
        var isDirectory: ObjCBool = false
        let path = home.appendingPathComponent(provider.configDirectory).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    nonisolated func detectedProviders() -> [AgentProvider] {
        AgentProvider.allCases.filter(isDetected)
    }

    private struct GrokInstallStamp: Equatable {
        let inode: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let installed: Bool
    }

    private static let grokInstallCache = OSAllocatedUnfairLock(initialState: [String: GrokInstallStamp]())

    /// Mtime-cached check for native Grok hooks, avoiding JSON reads on every duplicate compatibility hook.
    static func isGrokInstalled(home: URL) -> Bool {
        let url = AgentProvider.grok.hooksURL(home: home)
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            grokInstallCache.withLock { _ = $0.removeValue(forKey: url.path) }
            return false
        }
        let inode = info.st_ino
        let size = info.st_size
        let mtimeSec = info.st_mtimespec.tv_sec
        let mtimeNsec = info.st_mtimespec.tv_nsec
        if let cached = grokInstallCache.withLock({ $0[url.path] }),
           cached.inode == inode, cached.size == size,
           cached.mtimeSec == mtimeSec, cached.mtimeNsec == mtimeNsec {
            return cached.installed
        }
        let installed = (try? HookInstaller(home: home).isInstalled(.grok)) == true
        let stamp = GrokInstallStamp(inode: inode, size: size, mtimeSec: mtimeSec, mtimeNsec: mtimeNsec, installed: installed)
        grokInstallCache.withLock { cache in
            if cache.count >= 32, cache[url.path] == nil { cache.removeAll(keepingCapacity: true) }
            cache[url.path] = stamp
        }
        return installed
    }

    /// Recognizes both legacy JSON escaping and the current installed commands.
    nonisolated func isInstalled(_ provider: AgentProvider) throws -> Bool {
        guard let data = try Self.readIfPresent(provider.hooksURL(home: home)) else { return false }
        if provider.hooks.layout == .plugin { return OpenCodePluginTemplate.isOwned(data) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return hasOurHook(in: root, provider: provider)
    }

    private nonisolated func hasOurHook(in root: [String: Any], provider: AgentProvider) -> Bool {
        let key = provider.hooks.layout == .named ? "agentnotch" : "hooks"
        guard let events = root[key] as? [String: Any] else { return false }
        return events.values.contains { value in
            (value as? [[String: Any]] ?? []).contains { group in
                let handlers = group["hooks"] as? [[String: Any]] ?? [group]
                return handlers.contains { isOurs($0, provider: provider) }
            }
        }
    }

    /// Missing files can be created. All other read failures must abort an edit.
    private static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// Copies the bundled relay once before refreshing multiple providers.
    func prepareRelay() throws {
        try copyRelay()
    }

    func install(_ provider: AgentProvider, answering: Bool) throws {
        try copyRelay()
        _ = try write(provider, installing: true, answering: answering, onlyIfInstalled: false, syncRelay: false)
    }

    func uninstall(_ provider: AgentProvider) throws {
        _ = try write(provider, installing: false, answering: false, onlyIfInstalled: false, syncRelay: false)
    }

    /// Brings installed hooks and the relay up to date with a single read/parse per config file.
    func refresh(_ provider: AgentProvider, answering: Bool, syncRelay: Bool = true) throws -> Bool {
        try write(provider, installing: true, answering: answering, onlyIfInstalled: true, syncRelay: syncRelay)
    }

    private func copyRelay() throws {
        guard let bundledRelay, let data = try? Data(contentsOf: bundledRelay) else { throw Failure.relayMissing }
        guard (try? Data(contentsOf: relay)) != data else { return }
        try FileManager.default.createDirectory(at: relay.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: relay, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relay.path)
    }

    private func write(
        _ provider: AgentProvider, installing: Bool, answering: Bool, onlyIfInstalled: Bool, syncRelay: Bool
    ) throws -> Bool {
        // Dotfile managers often symlink these; write through to the real file.
        let hooksURL = provider.hooksURL(home: home)
        let url = hooksURL.resolvingSymlinksInPath()
        let existing = try Self.readIfPresent(url)
        let updated: Data?
        if provider.hooks.layout == .plugin {
            if onlyIfInstalled {
                guard let existing, OpenCodePluginTemplate.isOwned(existing) else { return false }
            }
            if let existing, !OpenCodePluginTemplate.isOwned(existing) {
                guard installing else { return false }
                throw Failure.foreignPlugin(url.path)
            }
            if syncRelay, installing { try copyRelay() }
            let socketURL = home.appendingPathComponent(".agentnotch/agent.sock")
            updated = installing ? OpenCodePluginTemplate.data(socketURL: socketURL, answering: answering) : nil
        } else {
            if onlyIfInstalled, existing == nil { return false }
            var root: [String: Any] = [:]
            if let existing, !existing.isEmpty {
                guard let object = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any] else {
                    throw Failure.notJSONObject(url.path)
                }
                root = object
            }
            if onlyIfInstalled {
                guard hasOurHook(in: root, provider: provider) else { return false }
            }
            if syncRelay, installing { try copyRelay() }
            let before = NSDictionary(dictionary: root)
            try configure(&root, provider: provider, installing: installing, answering: answering, path: url.path)
            // Leave the user's formatting alone when nothing of ours changed.
            guard !before.isEqual(to: root) else { return true }
            updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        }
        try Self.replace(at: url, original: existing, updated: updated)
        if provider == .grok {
            Self.grokInstallCache.withLock { _ = $0.removeValue(forKey: hooksURL.path) }
        }
        return true
    }

    /// Check the version read before the edit immediately before replacing or deleting it.
    static func replace(at url: URL, original: Data?, updated: Data?) throws {
        guard updated != original else { return }
        let files = FileManager.default
        if original == nil { try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let permissions = original == nil ? 0o600 : try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? 0o600
        guard try readIfPresent(url) == original else { throw Failure.changed(url.path) }
        if let updated {
            try updated.write(to: url, options: .atomic)
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        } else {
            try files.removeItem(at: url)
        }
    }

    private func configure(
        _ root: inout [String: Any], provider: AgentProvider, installing: Bool, answering: Bool, path: String
    ) throws {
        let answers = answering && provider.canAnswer
        let named = provider.hooks.layout == .named
        let key = named ? "agentnotch" : "hooks"
        guard var hooks = (root[key] ?? [String: Any]()) as? [String: Any] else { throw Failure.notJSONObject(path) }
        for (event, value) in hooks {
            guard let entries = value as? [[String: Any]] else {
                if installing, provider.hooks.events.contains(event) { throw Failure.notJSONObject("\(path) (\(event))") }
                continue
            }
            let kept: [[String: Any]] = entries.compactMap { entry in
                guard var handlers = entry["hooks"] as? [[String: Any]] else {
                    return isOurs(entry, provider: provider) ? nil : entry
                }
                guard handlers.contains(where: { isOurs($0, provider: provider) }) else { return entry }
                handlers.removeAll { isOurs($0, provider: provider) }
                guard !handlers.isEmpty else { return nil }
                var group = entry
                group["hooks"] = handlers
                return group
            }
            if !entries.isEmpty {
                hooks[event] = kept.isEmpty ? nil : kept
            }
        }
        if installing {
            for event in provider.hooks.events {
                hooks[event] = (hooks[event] as? [[String: Any]] ?? []) + entries(provider, event: event, answers: answers)
            }
            if provider.hooks.layout == .flat { root["version"] = root["version"] ?? 1 }
        }
        if root[key] != nil || !hooks.isEmpty { root[key] = named && hooks.isEmpty ? nil : hooks }
    }

    /// Match the executable and the complete generated argument list, including older shell quoting.
    private nonisolated func isOurs(_ handler: [String: Any], provider: AgentProvider) -> Bool {
        guard let command = (handler["command"] as? String)?.nonEmpty else { return false }
        if provider == .codex, handler["args"] == nil {
            let legacy = home.appendingPathComponent(".agentsnotch/bin/agentsnotch-hook").path
            if command == legacy || command == "'\(legacy)'" { return true }
        }
        let args: [String]
        if command == relay.path {
            guard let arguments = (handler["args"] ?? []) as? [String] else { return false }
            args = arguments
        } else {
            let quoted = "'\(relay.path.replacingOccurrences(of: "'", with: "'\\''"))'"
            guard let prefix = [quoted, relay.path].first(where: { command.hasPrefix($0 + " ") }) else { return false }
            args = command.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).map { token in
                if token.count >= 2, ["'", "\""].contains(String(token.prefix(1))), token.first == token.last {
                    return String(token.dropFirst().dropLast())
                }
                return String(token)
            }
        }
        if args.isEmpty { return provider == .codex }
        guard args.starts(with: ["--provider", provider.rawValue]) else { return false }
        let rest = args.dropFirst(2)
        return rest.isEmpty || rest.elementsEqual(["--answer"])
            || (provider == .antigravity && rest.count == 2 && rest.first == "--event")
    }

    /// Claude's PreToolUse in answer mode splits into a passive observer for most
    /// tools and a blocking handler for the two tools the notch can answer.
    private func entries(_ provider: AgentProvider, event: String, answers: Bool) -> [[String: Any]] {
        if provider.hooks.layout == .named {
            let hook = handler(provider, event: event, answers: false, eventFlag: true)
            return event == "PostToolUse" ? [["matcher": ".*", "hooks": [hook]]] : [hook]
        }
        guard provider.hooks.layout == .grouped else { return [handler(provider, event: event, answers: answers)] }
        guard provider == .claudeCode, answers, event == "PreToolUse" else {
            return [["hooks": [handler(provider, event: event, answers: answers)]]]
        }
        return [
            ["matcher": "^(?!AskUserQuestion$|ExitPlanMode$).*", "hooks": [handler(provider, event: event, answers: false)]],
            ["matcher": "AskUserQuestion|ExitPlanMode", "hooks": [handler(provider, event: event, answers: true, blocks: true)]],
        ]
    }

    private func handler(
        _ provider: AgentProvider, event: String, answers: Bool, blocks: Bool? = nil, eventFlag: Bool = false
    ) -> [String: Any] {
        let blocking = blocks ?? (answers && ["PermissionRequest", "Elicitation"].contains(event))
        let seconds = blocking ? 120 : provider == .codex && ["SessionEnd", "Interrupt"].contains(event) ? 3 : 5
        let timeout = provider == .geminiCLI ? seconds * 1_000 : seconds
        let arguments = ["--provider", provider.rawValue] + (eventFlag ? ["--event", event] : []) + (blocking ? ["--answer"] : [])
        if provider == .claudeCode {
            return ["type": "command", "command": relay.path, "args": arguments, "timeout": timeout, "async": !blocking]
        }
        let command = ([relay.path] + arguments).map { "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'" }
            .joined(separator: " ")
        return provider.hooks.layout == .flat
            ? ["command": command, "timeout": timeout]
            : ["type": "command", "command": command, "timeout": timeout]
    }
}
