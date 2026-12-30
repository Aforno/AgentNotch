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

    private struct FileStamp: Equatable {
        let inode: ino_t; let size: UInt64; let mtimeSec: Int; let mtimeNsec: Int
        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            inode = info.st_ino; size = UInt64(max(0, info.st_size))
            mtimeSec = info.st_mtimespec.tv_sec; mtimeNsec = info.st_mtimespec.tv_nsec
        }
    }

    static func resolve(_ payload: HookPayload, provider: AgentProvider, home: URL,
                        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                        subagentMissingTTL: TimeInterval = 4) -> ProviderContext {
        switch provider {
        case .codex: codex(payload, home: home.appendingPathComponent(".codex"))
        case .grok:
            grok(id: payload.sessionId, workspaces: [payload.workspaceRoot, payload.cwd], cwd: payload.cwd, home: home,
                 includeWorkflow: payload.hook?.isTurnEnd == true || [.subagentStart, .subagentStop, .sessionEnd].contains(payload.hook)
                    || payload.toolName?.lowercased() == "workflow", now: now, subagentMissingTTL: subagentMissingTTL)
        default: ProviderContext()
        }
    }

    // MARK: Codex

    private static func codex(_ payload: HookPayload, home: URL) -> ProviderContext {
        var context = ProviderContext()
        if payload.agentId == nil, payload.parentSessionId == nil, let title = codexTitle(payload.sessionId, home: home) {
            context.title = title; context.titleIsOfficial = true
        }
        // Automatic reviewers answer the approval themselves; nothing waits on the user.
        if payload.hook == .preToolUse {
            if payload.approvalsReviewer?.nonEmpty == nil { _ = codexReviewer(payload) }
        } else if payload.hook == .permissionRequest {
            let reviewer = payload.approvalsReviewer?.nonEmpty ?? codexReviewer(payload)
            context.requiresApproval = !["auto_review", "guardian_subagent"].contains(normalized(reviewer?.nonEmpty))
        }
        return context
    }

    private struct CodexIndexEntry { var stamp: FileStamp; var syncedOffset: UInt64; var titles: [String: String] }
    private static let maxCodexIndexTail: UInt64 = 8 << 20
    private static let codexIndexCache = OSAllocatedUnfairLock(initialState: [String: CodexIndexEntry]())

    /// Incremental append-only cache over the last 8 MiB of `session_index.jsonl`.
    static func codexTitle(_ sessionId: String, home: URL) -> String? {
        guard !sessionId.isEmpty, !sessionId.contains("/"), !sessionId.contains("\n") else { return nil }
        let url = home.appendingPathComponent("session_index.jsonl")
        guard let stamp = FileStamp(path: url.path) else {
            codexIndexCache.withLock { _ = $0.removeValue(forKey: url.path) }; return nil
        }
        let cached = codexIndexCache.withLock { $0[url.path] }
        if let cached, cached.stamp == stamp { return cached.titles[sessionId] }

        // Incremental append when same inode grew within the tail window.
        if let cached, cached.stamp.inode == stamp.inode, stamp.size > cached.stamp.size,
           stamp.size >= cached.syncedOffset, stamp.size - cached.syncedOffset <= maxCodexIndexTail,
           let delta = readSlice(url, offset: cached.syncedOffset, count: Int(stamp.size - cached.syncedOffset)) {
            var titles = cached.titles
            let nextOffset = parseCodexIndexLines(delta, baseOffset: cached.syncedOffset, into: &titles)
            storeCodexIndex(path: url.path, entry: CodexIndexEntry(stamp: stamp, syncedOffset: nextOffset, titles: titles))
            return titles[sessionId]
        }

        // Full tail reload (first read, rotation, truncation, or same-size rewrite).
        let length = min(stamp.size, maxCodexIndexTail); let tailStart = stamp.size - length
        guard var data = readSlice(url, offset: tailStart, count: Int(length)) else { return nil }
        var effectiveStart = tailStart
        if length < stamp.size {
            let trimmed = data.drop(while: { $0 == 0x0A }).drop(while: { $0 != 0x0A })
            effectiveStart += UInt64(trimmed.startIndex - data.startIndex); data = Data(trimmed)
        }
        var titles: [String: String] = [:]
        let nextOffset = parseCodexIndexLines(data, baseOffset: effectiveStart, into: &titles)
        storeCodexIndex(path: url.path, entry: CodexIndexEntry(stamp: stamp, syncedOffset: nextOffset, titles: titles))
        return titles[sessionId]
    }

    private static func storeCodexIndex(path: String, entry: CodexIndexEntry) {
        codexIndexCache.withLock { if $0.count >= 16, $0[path] == nil { $0.removeAll(keepingCapacity: true) }; $0[path] = entry }
    }

    private static func readSlice(_ url: URL, offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: offset)) != nil else { return nil }
        return try? file.read(upToCount: count)
    }

    /// Parses JSONL lines forward, returning the byte offset right after the last `\n`.
    private static func parseCodexIndexLines(_ data: Data, baseOffset: UInt64, into titles: inout [String: String]) -> UInt64 {
        var cursor = data.startIndex; var lastNewlineEnd = baseOffset
        while cursor < data.endIndex {
            let newline = data[cursor...].firstIndex(of: 0x0A)
            if let newline { lastNewlineEnd = baseOffset + UInt64(newline - data.startIndex + 1) }
            let line = data[cursor..<(newline ?? data.endIndex)]
            cursor = newline.map { $0 + 1 } ?? data.endIndex
            guard line.count >= 2, line.count <= 65_536, let brace = line.firstIndex(of: 0x7B),
                  let object = (try? JSONSerialization.jsonObject(with: Data(line[brace...]))) as? [String: Any],
                  let id = object["id"] as? String,
                  let rawTitle = (object["thread_name"] as? String) ?? (object["threadName"] as? String),
                  let title = TaskTitle.displayable(rawTitle) else { continue }
            titles[id] = title
        }
        return lastNewlineEnd
    }

    private struct CodexTurn: Hashable { let session: String; let turn: String; let path: String }
    private enum ReviewerCacheEntry { case resolved(String?); case absent(stamp: FileStamp, searchedHistory: Bool) }
    private enum TranscriptLookup { case found(String?); case notFound }
    private static let reviewers = OSAllocatedUnfairLock(initialState: [CodexTurn: ReviewerCacheEntry]())

    /// Warm the cache from the newest chunk on tool use. Only permission requests
    /// search older chunks, e.g. when Agent Notch starts midway through a long turn.
    private static func codexReviewer(_ payload: HookPayload) -> String? {
        guard let path = payload.transcriptPath?.nonEmpty, let turn = payload.turnId?.nonEmpty else { return nil }
        let searchHistory = payload.hook == .permissionRequest
        let key = CodexTurn(session: payload.sessionId, turn: turn, path: path)
        let cached = reviewers.withLock { $0[key] }
        if case let .resolved(value) = cached { return value }

        guard let stamp = FileStamp(path: path) else { return nil }
        var floorOffset: UInt64 = 0
        if case let .absent(prevStamp, prevFull) = cached {
            if prevStamp == stamp, prevFull || !searchHistory { return nil }
            if !searchHistory, prevStamp.inode == stamp.inode, stamp.size > prevStamp.size {
                floorOffset = prevStamp.size > 4_096 ? prevStamp.size - 4_096 : 0
            }
        }
        let lookup = transcriptReviewer(key, searchHistory: searchHistory, floorOffset: floorOffset)
        reviewers.withLock { cache in
            if cache.count >= 128, cache[key] == nil { cache.removeAll(keepingCapacity: true) }
            if case let .found(value) = lookup { cache[key] = .resolved(value) }
            else { cache[key] = .absent(stamp: stamp, searchedHistory: searchHistory) }
        }
        if case let .found(value) = lookup { return value }
        return nil
    }

    /// Read complete JSONL records newest first without splitting the 512 KiB chunk into an array.
    private static func transcriptReviewer(_ key: CodexTurn, searchHistory: Bool, floorOffset: UInt64) -> TranscriptLookup {
        guard let file = FileHandle(forReadingAtPath: key.path) else { return .notFound }
        defer { try? file.close() }
        guard var end = try? file.seekToEnd() else { return .notFound }
        let chunk = 512 * 1024; let marker = Data(#""turn_context""#.utf8); let lowerLimit = searchHistory ? 0 : floorOffset
        var suffix = Data()
        while end > lowerLimit {
            let count = min(UInt64(chunk), end - lowerLimit); end -= count
            guard (try? file.seek(toOffset: end)) != nil,
                  var data = try? file.read(upToCount: Int(count)), data.count == count else { return .notFound }
            data.append(suffix)
            let boundary = end == 0 ? 0 : data.firstIndex(of: 0x0A) ?? data.endIndex
            var cursor = data[boundary...]
            while let match = cursor.range(of: marker, options: .backwards) {
                let start = cursor[..<match.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? cursor.startIndex
                let stop = cursor[match.upperBound...].firstIndex(of: 0x0A) ?? cursor.endIndex
                let line = cursor[start..<stop]; cursor = cursor[..<start]
                guard let record = JSONValue.decode(from: Data(line)),
                      record["type"]?.string == "turn_context", let context = record["payload"],
                      context.string("turn_id", "turnId") == key.turn else { continue }
                return .found(context.string("approvals_reviewer", "approvalsReviewer")?.nonEmpty)
            }
            guard searchHistory else { break }
            suffix = data.prefix(min(boundary, chunk))
        }
        return .notFound
    }

    // MARK: Grok

    private struct GrokSubagentKey: Hashable { let bucketPath: String; let id: String }
    private enum GrokSubagentEntry {
        case found(parentID: String, role: String?, owner: URL); case missing(mtimeSec: Int, mtimeNsec: Int, expiresAt: TimeInterval)
    }
    private struct GrokSummaryEntry { let stamp: FileStamp; let title: String? }
    private static let grokSubagents = OSAllocatedUnfairLock(initialState: [GrokSubagentKey: GrokSubagentEntry]())
    private static let grokSummaries = OSAllocatedUnfairLock(initialState: [String: GrokSummaryEntry]())

    static func restoredWorkflow(for session: AgentSession, home: URL) -> AgentEvent? {
        guard session.provider == .grok, session.id.hasPrefix("grok:"), let cwd = session.cwd else { return nil }
        return grok(id: String(session.id.dropFirst(5)), workspaces: [cwd], cwd: cwd, home: home, includeWorkflow: true).workflowEvent
    }

    /// Walks `~/.grok/sessions/<workspace>/<session>` for the session's title,
    /// its parent (when it is a subagent), and the owner's latest workflow run.
    private static func grok(id: String, workspaces: [String?], cwd: String?, home: URL, includeWorkflow: Bool,
                             now: TimeInterval = ProcessInfo.processInfo.systemUptime, subagentMissingTTL: TimeInterval = 4) -> ProviderContext {
        var context = ProviderContext()
        guard !id.isEmpty, !id.contains("/"), id != "..", id != "." else { return context }
        var seenWorkspaces = Set<String>()
        for workspace in workspaces.compactMap({ $0?.nonEmpty }) {
            let standardized = URL(fileURLWithPath: workspace).standardized.path
            guard seenWorkspaces.insert(standardized).inserted else { continue }
            let encoded = standardized.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? workspace
            let bucket = home.appendingPathComponent(".grok/sessions/\(encoded)", isDirectory: true)
            let own = bucket.appendingPathComponent(id, isDirectory: true)
            var ownerDirectory: URL?
            if FileManager.default.fileExists(atPath: own.path) { ownerDirectory = own }
            else if let found = resolveGrokSubagent(id: id, in: bucket, now: now, missingTTL: subagentMissingTTL) {
                context.parentSessionId = found.parentID; context.agentRole = found.role; ownerDirectory = found.owner
            }
            guard let ownerDirectory else { continue }
            context.title = grokSummaryTitle(in: ownerDirectory)
            if includeWorkflow { context.workflowEvent = grokWorkflow(in: ownerDirectory, cwd: cwd) }
            return context
        }
        return context
    }

    private static func resolveGrokSubagent(id: String, in bucket: URL, now: TimeInterval,
                                            missingTTL: TimeInterval) -> (parentID: String, role: String?, owner: URL)? {
        guard let bucketStamp = FileStamp(path: bucket.path) else { return nil }
        let key = GrokSubagentKey(bucketPath: bucket.path, id: id)
        if let cached = grokSubagents.withLock({ $0[key] }) {
            switch cached {
            case let .found(parentID, role, owner): return (parentID, role, owner)
            case let .missing(sec, nsec, exp) where sec == bucketStamp.mtimeSec && nsec == bucketStamp.mtimeNsec && now < exp: return nil
            case .missing: break
            }
        }
        let parents = (try? FileManager.default.contentsOfDirectory(at: bucket, includingPropertiesForKeys: nil)) ?? []
        for parent in parents {
            guard let meta = readJSON(parent.appendingPathComponent("subagents/\(id)/meta.json")),
                  let parentID = meta["parent_session_id"]?.string else { continue }
            let role = meta.string("description", "subagent_type")
            storeGrokSubagent(key, .found(parentID: parentID, role: role, owner: parent))
            return (parentID, role, parent)
        }
        storeGrokSubagent(key, .missing(mtimeSec: bucketStamp.mtimeSec, mtimeNsec: bucketStamp.mtimeNsec, expiresAt: now + missingTTL))
        return nil
    }

    private static func storeGrokSubagent(_ key: GrokSubagentKey, _ entry: GrokSubagentEntry) {
        grokSubagents.withLock { if $0.count >= 256, $0[key] == nil { $0.removeAll(keepingCapacity: true) }; $0[key] = entry }
    }

    private static func grokSummaryTitle(in directory: URL) -> String? {
        let url = directory.appendingPathComponent("summary.json")
        guard let stamp = FileStamp(path: url.path) else { return nil }
        if let cached = grokSummaries.withLock({ $0[url.path] }), cached.stamp == stamp { return cached.title }
        let summary = readJSON(url)
        let title = TaskTitle.displayable(summary?["generated_title"]?.string)
            ?? TaskTitle.displayable(summary?["session_summary"]?.string)
        grokSummaries.withLock { cache in
            if cache.count >= 128, cache[url.path] == nil { cache.removeAll(keepingCapacity: true) }
            cache[url.path] = GrokSummaryEntry(stamp: stamp, title: title)
        }
        return title
    }

    private static func grokWorkflow(in directory: URL, cwd: String?) -> AgentEvent? {
        let runs = (try? FileManager.default.contentsOfDirectory(
            at: directory.appendingPathComponent("workflows"), includingPropertiesForKeys: nil
        )) ?? []
        // Stat modification dates first so only the single newest valid `state.json` is read and decoded.
        let candidates: [(url: URL, modified: Date)] = runs.compactMap { run in
            let url = run.appendingPathComponent("state.json")
            guard let stamp = FileStamp(path: url.path) else { return nil }
            return (url, Date(timeIntervalSince1970: TimeInterval(stamp.mtimeSec) + TimeInterval(stamp.mtimeNsec) / 1e9))
        }.sorted { $0.modified > $1.modified }
        guard let latest = candidates.lazy.compactMap({ c -> (state: JSONValue, modified: Date)? in
            readJSON(c.url)?["state"].map { ($0, c.modified) }
        }).first,
              let runId = latest.state["run_id"]?.string, let name = latest.state["name"]?.string else { return nil }
        let state = latest.state

        let status: WorkflowStatus = switch state["status"]?.string?.lowercased() {
        case "completed", "complete", "done": .completed; case "failed", "error": .failed
        case "blocked", "cancelled", "canceled", "interrupted": .blocked
        case "waiting", "paused": .waiting; case "pending": .pending; default: .running
        }
        let phase = state["current_phase"]?.string
        let phases = (state["phases"]?.array ?? []).compactMap { $0["title"]?.string }
        let current = phases.firstIndex { $0 == phase }
        let steps = phases.enumerated().map { index, title in
            let stepStatus: StepStatus = switch (status, current.map { index - $0 }) {
            case (.completed, _): .completed; case (_, nil): .pending
            case let (_, offset?) where offset < 0: .completed; case let (_, offset?) where offset > 0: .pending
            case (.failed, _): .failed; case (.blocked, _), (.waiting, _): .blocked; default: .inProgress
            }
            return AgentStep(id: "\(runId):phase:\(index)", title: title, status: stepStatus)
        }
        let agentState: AgentState = switch status {
        case .completed: .completed; case .failed: .failed
        case .blocked, .waiting: .waitingForUser; case .pending: .starting; case .running: .running
        }
        return AgentEvent(
            sessionId: AgentProvider.grok.sessionID(directory.lastPathComponent), provider: .grok, state: agentState,
            activity: phase.map { "Workflow · \($0)" } ?? "Workflow \(status.rawValue)",
            timestamp: latest.modified, task: state["objective"]?.string ?? name, cwd: cwd,
            workflow: WorkflowUpdate(id: runId, title: name, status: status, steps: steps)
        )
    }

    private static func readJSON(_ url: URL) -> JSONValue? { (try? Data(contentsOf: url)).flatMap(JSONValue.decode(from:)) }
}

/// Reads another process's identity through libproc and sysctl.
enum ProcessInfoReader {
    /// The hook's agent, past any short-lived `$SHELL -c` wrapper (Cursor),
    /// plus the terminal hints from the hook's environment.
    static func origin(parentPID: Int32, environment: [String: String]) -> AgentOrigin? {
        var pid = parentPID
        var resolved = bsdInfo(pid)
        for _ in 0..<2 {
            guard let info = resolved, ["sh", "bash", "zsh", "dash", "fish", "ksh"].contains(command(info)),
                  info.pbi_ppid > 1 else { break }
            pid = Int32(info.pbi_ppid)
            resolved = bsdInfo(pid)
        }
        let program = environment["TERM_PROGRAM"]?.nonEmpty
        let tmuxSocket = environment["TMUX"]?.split(separator: ",", maxSplits: 1).first.map(String.init)?.nonEmpty
        let startedAt = resolved.map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1e6) }
        let origin = AgentOrigin(
            bundleIdentifier: environment["AGENTS_NOTCH_BUNDLE_IDENTIFIER"]?.nonEmpty
                ?? environment["__CFBundleIdentifier"]?.nonEmpty
                ?? program.flatMap { AgentOrigin.terminalPrograms[$0.lowercased()] },
            processIdentifier: pid > 0 ? pid : nil, processStartedAt: startedAt, terminalProgram: program,
            terminalSessionIdentifier: ["TERM_SESSION_ID", "ITERM_SESSION_ID", "WEZTERM_PANE", "KITTY_WINDOW_ID"]
                .lazy.compactMap { environment[$0]?.nonEmpty }.first,
            tmuxPane: environment["TMUX_PANE"]?.nonEmpty, tmuxSocket: tmuxSocket,
            kittyListenOn: environment["KITTY_LISTEN_ON"]?.nonEmpty,
            tty: environment["TTY"]?.nonEmpty ?? resolved.flatMap { ttyPath($0.e_tdev) }
        )
        return origin == AgentOrigin() ? nil : origin
    }

    static func startedAt(_ pid: Int32) -> Date? {
        bsdInfo(pid).map { Date(timeIntervalSince1970: TimeInterval($0.pbi_start_tvsec) + TimeInterval($0.pbi_start_tvusec) / 1e6) }
    }

    /// The process's argv, or nil when it is gone or unreadable.
    static func arguments(_ pid: Int32) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]; var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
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
        var info = proc_bsdinfo(); let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return pid > 0 && proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}

extension HookMapper {
    /// Rewrites vendor-specific shapes into the common payload before mapping.
    static func normalize(_ payload: inout HookPayload, provider: AgentProvider, agentPID: Int32?) {
        switch provider {
        case .antigravity:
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
            case .userPromptSubmit where payload.invocationNum == 0: payload.hookEventName = HookEventName.sessionStart.rawValue
            case .postToolUse where payload.error?.nonEmpty != nil: payload.hookEventName = HookEventName.postToolUseFailure.rawValue
            case .stop where normalized(payload.reason) == "max_steps_exceeded":
                payload.hookEventName = HookEventName.stopCancelled.rawValue; payload.reason = "max_turns"
            default: break
            }
        case .cursor where payload.hook == .sessionStart:
            let arguments = agentPID.flatMap(ProcessInfoReader.arguments)?.dropFirst() ?? []
            if arguments.contains(where: { $0 == "-p" || $0 == "--print" || $0.hasPrefix("--print=") }) { payload.source = "print" }
        default: break
        }
    }
}
