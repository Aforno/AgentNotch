import AppKit

/// Where "Open" can take the user for a session, best first.
enum OpenDestination: Hashable, Identifiable {
    // NSAppleScript work off the main thread must be serialized, in click order.
    private static let terminalQueue = DispatchQueue(label: "agentnotch.terminal-focus", qos: .userInitiated)

    case codexThread(URL)
    case session(URL)
    case application(AgentOrigin)
    case terminal(AgentOrigin)
    case folder(String)

    var id: String { title }

    var title: String { look.title }
    var systemImage: String { look.symbol }

    private var look: (title: String, symbol: String) {
        switch self {
        case .codexThread: ("Open in Codex", "arrow.up.forward.app")
        case .session: ("Open session", "arrow.up.forward.app")
        case .application: ("Open app", "arrow.up.forward.app")
        case .terminal: ("Open terminal", "terminal")
        case .folder: ("Reveal repository", "folder")
        }
    }

    static func all(for session: AgentSession) -> [OpenDestination] {
        var destinations: [OpenDestination] = []
        if let url = codexThreadURL(for: session) { destinations.append(.codexThread(url)) }
        if destinations.isEmpty, let url = session.applicationURL, session.provider.allowsSessionURL(url) {
            destinations.append(.session(url))
        }
        if let origin = session.origin {
            if origin.isTerminalEmulator {
                destinations.append(.terminal(origin))
            } else if origin.bundleIdentifier != nil {
                destinations.append(.application(origin))
            }
        }
        if destinations.isEmpty, session.provider != .codex, let cwd = session.cwd { destinations.append(.folder(cwd)) }
        return destinations
    }

    @MainActor
    func open() {
        switch self {
        case let .codexThread(url), let .session(url):
            NSWorkspace.shared.open(url)
        case let .application(origin):
            Self.activate(origin)
        case let .terminal(origin):
            Self.terminalQueue.async {
                Self.focusPane(origin)
                if let script = Self.terminalFocusScript(origin),
                   NSAppleScript(source: script)?.executeAndReturnError(nil) != nil { return }
                // Finish any fallback activation before the next request can select its tab.
                DispatchQueue.main.sync {
                    if let url = Self.iTermRevealURL(origin), NSWorkspace.shared.open(url) { return }
                    Self.activate(origin)
                }
            }
        case let .folder(path):
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    /// Children open their parent thread. Roots need the official index title
    /// so a helper's id is never advertised as a thread.
    static func codexThreadURL(for session: AgentSession) -> URL? {
        guard session.provider == .codex, session.isSubagent || session.officialTitle else { return nil }
        let id = (session.parentSessionId ?? session.id).split(separator: ":").dropFirst().first.map(String.init) ?? ""
        guard id.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil else { return nil }
        return URL(string: "codex://threads/\(id)")
    }

    @MainActor
    private static func activate(_ origin: AgentOrigin) {
        if origin.isRunning, let pid = origin.processIdentifier,
           NSRunningApplication(processIdentifier: pid)?.activate() == true { return }
        guard let bundle = origin.bundleIdentifier ?? origin.terminalProgram.flatMap({ AgentOrigin.terminalPrograms[$0.lowercased()] })
        else { return }
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.activate() == true { return }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    static func iTermRevealURL(_ origin: AgentOrigin) -> URL? {
        guard origin.bundleIdentifier == "com.googlecode.iterm2",
              let id = origin.terminalSessionIdentifier, id.wholeMatch(of: /[A-Za-z0-9_:.\-]{1,128}/) != nil
        else { return nil }
        return URL(string: "iterm2:///reveal?sessionid=\(id)")
    }

    /// Builds a validated pane-focus CLI invocation for tmux, WezTerm, or Kitty.
    static func paneFocusCommand(_ origin: AgentOrigin) -> (executable: String, arguments: [String])? {
        if let pane = origin.tmuxPane, pane.wholeMatch(of: /%\d{1,12}/) != nil {
            var args: [String] = []
            if let socket = origin.tmuxSocket, socket.hasPrefix("/"), !socket.contains("\n") {
                args += ["-S", socket]
            }
            args += ["select-window", "-t", pane, ";", "select-pane", "-t", pane]
            return ("tmux", args)
        }
        let bundle = origin.bundleIdentifier ?? origin.terminalProgram.flatMap { AgentOrigin.terminalPrograms[$0.lowercased()] }
        if bundle == "com.github.wez.wezterm", let pane = origin.terminalSessionIdentifier,
           pane.wholeMatch(of: /\d{1,12}/) != nil {
            return ("wezterm", ["cli", "activate-pane", "--pane-id", pane])
        }
        if bundle == "net.kovidgoyal.kitty", let window = origin.terminalSessionIdentifier,
           window.wholeMatch(of: /\d{1,12}/) != nil {
            var args = ["@"]
            if let listenOn = origin.kittyListenOn,
               listenOn.wholeMatch(of: #/(unix|tcp):[A-Za-z0-9_./:@\-]{1,256}/#) != nil {
                args += ["--to", listenOn]
            }
            args += ["focus-window", "--match", "id:\(window)"]
            return ("kitty", args)
        }
        return nil
    }

    private static func focusPane(_ origin: AgentOrigin) {
        guard let command = paneFocusCommand(origin), let executable = resolveExecutable(command.executable) else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = command.arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return }
        // A stalled terminal CLI should not hold the queue indefinitely.
        if finished.wait(timeout: .now() + 2) == .timedOut, process.isRunning { process.terminate() }
    }

    private static func resolveExecutable(_ name: String) -> URL? {
        let directories = [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
            "/Applications/WezTerm.app/Contents/MacOS", "/Applications/kitty.app/Contents/MacOS",
        ]
        return directories.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Selects the Terminal.app tab whose tty matches. Only `/dev/ttysNNN` paths are interpolated.
    static func terminalFocusScript(_ origin: AgentOrigin) -> String? {
        guard origin.bundleIdentifier == "com.apple.Terminal", let tty = origin.tty,
              tty.wholeMatch(of: /\/dev\/ttys?\d+/) != nil else { return nil }
        return """
        tell application "Terminal"
          activate
          repeat with w in windows
            repeat with t in tabs of w
              if tty of t is "\(tty)" then
                set selected of t to true
                set frontmost of w to true
                return
              end if
            end repeat
          end repeat
        end tell
        """
    }
}

extension AgentProvider {
    /// Only provider-owned HTTPS links may be used to reopen a conversation.
    func allowsSessionURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        let domains: [String] = switch self {
        case .codex: ["chatgpt.com"]
        case .claudeCode: ["claude.ai"]
        case .grok: ["grok.com", "x.com"]
        case .geminiCLI: ["gemini.google.com"]
        case .antigravity: ["antigravity.google"]
        case .openCode: ["opencode.ai"]
        case .cursor: ["cursor.com"]
        }
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
