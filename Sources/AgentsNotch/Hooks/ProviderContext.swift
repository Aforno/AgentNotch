import Darwin
import Foundation
import os

/// Evidence read from provider-owned files: Codex titles and reviewer context,
/// Grok's session tree and workflow state. Missing evidence changes nothing.
struct ProviderContext {
    var requiresApproval = true
    var title: String?
    var titleIsOfficial = false
    var parentSessionId: String?
    var agentRole: String?
    var workflowEvent: AgentEvent?

    static func resolve(_ payload: HookPayload, provider: AgentProvider, home: URL) -> ProviderContext {
        switch provider {
        case .codex: codex(payload, home: home.appendingPathComponent(".codex"))
        case .grok:
            grok(id: payload.sessionId, workspaces: [payload.workspaceRoot, payload.cwd], cwd: payload.cwd, home: home,
                 includeWorkflow: payload.hook?.isTurnEnd == true || [.subagentStart, .subagentStop, .sessionEnd].contains(payload.hook)
                    || payload.toolName?.lowercased() == "workflow")
        default: ProviderContext()
        }
    }

    // MARK: Codex

    private static func codex(_ payload: HookPayload, home: URL) -> ProviderContext {
        var context = ProviderContext()
        if payload.agentId == nil, payload.parentSessionId == nil, let title = codexTitle(payload.sessionId, home: home) {
            context.title = title
            context.titleIsOfficial = true
        }
        // Automatic reviewers answer the approval themselves; nothing waits on the user.
        if payload.hook == .preToolUse {
            _ = codexReviewer(payload)
        } else if payload.hook == .permissionRequest {
            let reviewer = payload.approvalsReviewer?.nonEmpty ?? codexReviewer(payload)
            context.requiresApproval = !["auto_review", "guardian_subagent"].contains(normalized(reviewer?.nonEmpty))
        }
        return context
    }

    /// Search the last 8 MiB of the append-only index for the newest usable title.
    static func codexTitle(_ sessionId: String, home: URL) -> String? {
        guard !sessionId.isEmpty, !sessionId.contains("/"), !sessionId.contains("\n"),
              let file = try? FileHandle(forReadingFrom: home.appendingPathComponent("session_index.jsonl")) else { return nil }
        defer { try? file.close() }
        guard let end = try? file.seekToEnd() else { return nil }
        let length = min(end, 8 << 20)
        guard (try? file.seek(toOffset: end - length)) != nil,
              var remaining = try? file.read(upToCount: Int(length)) else { return nil }

        // As before, discard the first nonempty record when the read may have cut it in half.
        if length < end {
            remaining = remaining.drop(while: { $0 == 0x0A }).drop(while: { $0 != 0x0A })
        }

        // Search by ID so we only decode candidate lines, skipping each one in full.
        let needle = Data(sessionId.utf8)
        while let match = remaining.range(of: needle, options: .backwards) {
            let newline = remaining[..<match.lowerBound].lastIndex(of: 0x0A)
            let start = newline.map { $0 + 1 } ?? remaining.startIndex
            let stop = remaining[match.upperBound...].firstIndex(of: 0x0A) ?? remaining.endIndex
            let line = remaining[start..<stop]
            remaining = remaining[..<start]
            guard let record = try? JSONDecoder().decode(JSONValue.self, from: line),
                  record["id"]?.string == sessionId,
                  let title = TaskTitle.displayable(record.string("thread_name", "threadName")) else { continue }
            return title
        }
        return nil
    }

    private struct CodexTurn: Hashable {
        let session: String
        let turn: String
        let path: String
    }

    private static let reviewers = OSAllocatedUnfairLock(initialState: [CodexTurn: String]())

    /// Warm the cache from the newest chunk on tool use. Only permission requests
    /// search older chunks, e.g. when Agent Notch starts midway through a long turn.
    private static func codexReviewer(_ payload: HookPayload) -> String? {
        guard let path = payload.transcriptPath?.nonEmpty, let turn = payload.turnId?.nonEmpty else { return nil }
        let key = CodexTurn(session: payload.sessionId, turn: turn, path: path)
        if let cached = reviewers.withLock({ $0[key] }) { return cached }
        guard let reviewer = transcriptReviewer(key, searchHistory: payload.hook == .permissionRequest) else { return nil }
        reviewers.withLock { cache in
            if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
            cache[key] = reviewer
        }
        return reviewer
    }

    /// Read complete JSONL records newest first, carrying a split record across
    /// chunk boundaries without buffering arbitrarily large tool outputs.
    private static func transcriptReviewer(_ key: CodexTurn, searchHistory: Bool) -> String? {
        guard let file = FileHandle(forReadingAtPath: key.path) else { return nil }
        defer { try? file.close() }
        guard var end = try? file.seekToEnd() else { return nil }
        let chunk = 512 * 1024
        let marker = Data(#""turn_context""#.utf8)
        var suffix = Data()
        while end > 0 {
            let count = min(UInt64(chunk), end)
            end -= count
            guard (try? file.seek(toOffset: end)) != nil,
                  var data = try? file.read(upToCount: Int(count)), data.count == count else { return nil }
            data.append(suffix)
            let boundary = end == 0 ? 0 : data.firstIndex(of: 0x0A) ?? data.endIndex
            let records = data[boundary...]
            if records.range(of: marker) != nil {
                for line in records.split(separator: 0x0A).reversed() where line.range(of: marker) != nil {
                    guard let record = try? JSONDecoder().decode(JSONValue.self, from: line),
                          record["type"]?.string == "turn_context", let context = record["payload"],
                          context.string("turn_id", "turnId") == key.turn else { continue }
                    return context.string("approvals_reviewer", "approvalsReviewer")?.nonEmpty
                }
            }
            guard searchHistory else { break }
            suffix = data.prefix(min(boundary, chunk))
        }
        return nil
    }

    // MARK: Grok

    static func restoredWorkflow(for session: AgentSession, home: URL) -> AgentEvent? {
        guard session.provider == .grok, session.id.hasPrefix("grok:"), let cwd = session.cwd else { return nil }
        return grok(id: String(session.id.dropFirst(5)), workspaces: [cwd], cwd: cwd, home: home, includeWorkflow: true).workflowEvent
    }

    /// Walks `~/.grok/sessions/<workspace>/<session>` for the session's title,
    /// its parent (when it is a subagent), and the owner's latest workflow run.
    private static func grok(id: String, workspaces: [String?], cwd: String?, home: URL, includeWorkflow: Bool) -> ProviderContext {
        var context = ProviderContext()
        guard !id.isEmpty, !id.contains("/"), id != "..", id != "." else { return context }
        for workspace in workspaces.compactMap({ $0?.nonEmpty }) {
            let encoded = URL(fileURLWithPath: workspace).standardized.path
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? workspace
            let bucket = home.appendingPathComponent(".grok/sessions/\(encoded)", isDirectory: true)
            let own = bucket.appendingPathComponent(id, isDirectory: true)
            var ownerDirectory: URL?
            if FileManager.default.fileExists(atPath: own.path) {
                ownerDirectory = own
            } else if let parents = try? FileManager.default.contentsOfDirectory(at: bucket, includingPropertiesForKeys: nil) {
                for parent in parents {
                    guard let meta = readJSON(parent.appendingPathComponent("subagents/\(id)/meta.json")),
                          let parentID = meta["parent_session_id"]?.string else { continue }
                    context.parentSessionId = parentID
                    context.agentRole = meta.string("description", "subagent_type")
                    ownerDirectory = parent
                    break
                }
            }
            guard let ownerDirectory else { continue }
            let summary = readJSON(ownerDirectory.appendingPathComponent("summary.json"))
            context.title = TaskTitle.displayable(summary?["generated_title"]?.string)
                ?? TaskTitle.displayable(summary?["session_summary"]?.string)
            if includeWorkflow { context.workflowEvent = grokWorkflow(in: ownerDirectory, cwd: cwd) }
            return context
        }
        return context
    }

    private static func grokWorkflow(in directory: URL, cwd: String?) -> AgentEvent? {
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("workflows"), includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let latest = runs.compactMap { run -> (state: JSONValue, modified: Date)? in
            let url = run.appendingPathComponent("state.json")
            guard let state = readJSON(url)?["state"] else { return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (state, modified ?? .distantPast)
        }.max { $0.modified < $1.modified }
        guard let latest else { return nil }
        let state = latest.state
        guard let runId = state["run_id"]?.string, let name = state["name"]?.string else { return nil }

        let status: WorkflowStatus = switch state["status"]?.string?.lowercased() {
        case "completed", "complete", "done": .completed
        case "failed", "error": .failed
        case "blocked", "cancelled", "canceled", "interrupted": .blocked
        case "waiting", "paused": .waiting
        case "pending": .pending
        default: .running
        }
        let phase = state["current_phase"]?.string
        let phases = (state["phases"]?.array ?? []).compactMap { $0["title"]?.string }
        let current = phases.firstIndex { $0 == phase }
        let steps = phases.enumerated().map { index, title in
            let stepStatus: StepStatus = switch (status, current.map { index - $0 }) {
            case (.completed, _): .completed
            case (_, nil): .pending
            case let (_, offset?) where offset < 0: .completed
            case let (_, offset?) where offset > 0: .pending
            case (.failed, _): .failed
            case (.blocked, _), (.waiting, _): .blocked
            default: .inProgress
            }
            return AgentStep(id: "\(runId):phase:\(index)", title: title, status: stepStatus)
        }
        let agentState: AgentState = switch status {
        case .completed: .completed
        case .failed: .failed
        case .blocked, .waiting: .waitingForUser
        case .pending: .starting
        case .running: .running
        }
        return AgentEvent(
            sessionId: AgentProvider.grok.sessionID(directory.lastPathComponent), provider: .grok, state: agentState,
            activity: phase.map { "Workflow · \($0)" } ?? "Workflow \(status.rawValue)",
            timestamp: latest.modified, task: state["objective"]?.string ?? name, cwd: cwd,
            workflow: WorkflowUpdate(id: runId, title: name, status: status, steps: steps)
        )
    }

    private static func readJSON(_ url: URL) -> JSONValue? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}

/// Reads another process's identity through libproc and sysctl.
enum ProcessInfoReader {
    /// The hook's agent, past any short-lived `$SHELL -c` wrapper (Cursor),
    /// plus the terminal hints from the hook's environment.
    static func origin(parentPID: Int32, environment: [String: String]) -> AgentOrigin? {
        var pid = parentPID
        for _ in 0..<2 {
            guard let info = bsdInfo(pid), ["sh", "bash", "zsh", "dash", "fish", "ksh"].contains(command(info)),
                  info.pbi_ppid > 1 else { break }
            pid = Int32(info.pbi_ppid)
        }
        let program = environment["TERM_PROGRAM"]?.nonEmpty
        let tmuxSocket = environment["TMUX"]?.split(separator: ",", maxSplits: 1).first.map(String.init)?.nonEmpty
        let origin = AgentOrigin(
            bundleIdentifier: environment["AGENTS_NOTCH_BUNDLE_IDENTIFIER"]?.nonEmpty
                ?? environment["__CFBundleIdentifier"]?.nonEmpty
                ?? program.flatMap { AgentOrigin.terminalPrograms[$0.lowercased()] },
            processIdentifier: pid > 0 ? pid : nil,
            processStartedAt: startedAt(pid),
            terminalProgram: program,
            terminalSessionIdentifier: ["TERM_SESSION_ID", "ITERM_SESSION_ID", "WEZTERM_PANE", "KITTY_WINDOW_ID"]
                .lazy.compactMap { environment[$0]?.nonEmpty }.first,
            tmuxPane: environment["TMUX_PANE"]?.nonEmpty,
            tmuxSocket: tmuxSocket,
            kittyListenOn: environment["KITTY_LISTEN_ON"]?.nonEmpty,
            tty: environment["TTY"]?.nonEmpty ?? bsdInfo(pid).flatMap { ttyPath($0.e_tdev) }
        )
        return origin == AgentOrigin() ? nil : origin
    }

    static func startedAt(_ pid: Int32) -> Date? {
        bsdInfo(pid).map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1e6) }
    }

    /// The process's argv, or nil when it is gone or unreadable.
    static func arguments(_ pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        // Layout: argc, exec path, NUL padding, then argc NUL-terminated arguments.
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let strings = buffer[4..<size].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        return Array(strings.dropFirst().prefix(argc))
    }

    private static func ttyPath(_ device: UInt32) -> String? {
        guard device != 0, device != .max, let name = devname(dev_t(device), S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    private static func command(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return pid > 0 && proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}

extension HookMapper {
    /// Rewrites vendor-specific shapes into the common payload before mapping.
    static func normalize(_ payload: inout HookPayload, provider: AgentProvider, agentPID: Int32?) {
        switch provider {
        case .antigravity:
            // ACP-native tools are the IDE's file tools; PascalCase and snake_case args mean the same.
            let renames = ["client_create_file": "write_to_file", "client_write_file": "write_to_file",
                           "client_edit_file": "replace_file_content", "client_view_file": "view_file"]
            payload.toolName = toolID(payload.toolName).flatMap { renames[$0] } ?? payload.toolName
            if case var .object(input) = payload.toolInput {
                input["command"] = input["command"] ?? input["CommandLine"] ?? input["command_line"]
                input["file_path"] = input["file_path"] ?? ["TargetFile", "target_file", "AbsolutePath", "absolute_path"]
                    .lazy.compactMap { input[$0] }.first
                payload.toolInput = .object(input)
            }
            switch payload.hook {
            case .userPromptSubmit where payload.invocationNum == 0:
                payload.hookEventName = HookEventName.sessionStart.rawValue
            case .postToolUse where payload.error?.nonEmpty != nil:
                payload.hookEventName = HookEventName.postToolUseFailure.rawValue
            case .stop where normalized(payload.reason) == "max_steps_exceeded":
                payload.hookEventName = HookEventName.stopCancelled.rawValue
                payload.reason = "max_turns"
            default: break
            }
        case .cursor where payload.hook == .sessionStart:
            // Headless `agent -p` runs never fire prompt or stop hooks; mark them so their start shows.
            let arguments = agentPID.flatMap(ProcessInfoReader.arguments)?.dropFirst() ?? []
            if arguments.contains(where: { $0 == "-p" || $0 == "--print" || $0.hasPrefix("--print=") }) {
                payload.source = "print"
            }
        default:
            break
        }
    }
}
