import Foundation
import os

/// Title cleanup shared by every provider: drop placeholders, markup tags,
/// system prompts, and app housekeeping so only real task text reaches the UI.
enum TaskTitle {
    static let untitled = "Untitled task"

    /// The first displayable line of a prompt, capped for list rows.
    static func fromPrompt(_ prompt: String) -> String? {
        prompt.split(whereSeparator: \.isNewline).lazy.compactMap { displayable(String($0)) }.first?.concise(140)
    }

    static func displayable(_ task: String?) -> String? {
        guard let text = task?.nonEmpty, text != untitled, !isHousekeeping(text) else { return nil }
        let stripped = text.replacing(/\[Image #\d+\]/, with: "").nonEmpty
        guard let stripped, !isMarkupTag(stripped), !stripped.lowercased().hasPrefix("you are ") else { return nil }
        return stripped
    }

    static func isHousekeeping(_ task: String) -> Bool {
        let lowered = task.lowercased()
        return lowered.contains("memory writing agent") || lowered.contains("<in-app-browser-context")
    }

    /// App-owned helper runs (Codex commit messages, memory writers) stay out of user lists.
    static func isInternalHelper(_ task: String?, provider: AgentProvider) -> Bool {
        guard let task = task?.nonEmpty else { return false }
        return isHousekeeping(task) || provider == .codex
            && task.lowercased().hasPrefix("using the supplied git context below, generate a git commit message")
    }

    /// Keeps the first real title. A session-start repository name is a
    /// placeholder that a later prompt may replace.
    static func merged(current: String, incoming: String?, projectName: String?) -> String {
        guard let incoming = displayable(incoming) else { return current }
        return displayable(current) == nil || current == projectName ? incoming : current
    }

    private static func isMarkupTag(_ text: String) -> Bool {
        text.wholeMatch(of: /<\/?[A-Za-z][A-Za-z0-9_-]*(?:\s[^>]*)?>/) != nil
    }
}

/// Display name for a working directory. Linked git worktrees resolve to the
/// main repository name instead of the worktree folder.
enum ProjectIdentity {
    private static let cache = OSAllocatedUnfairLock(initialState: [String: String?]())
    private static let maxCacheEntries = 512

    static func name(of directory: String?) -> String? {
        guard let path = directory?.nonEmpty.map({ ($0 as NSString).expandingTildeInPath }) else { return nil }
        if let cached = cache.withLock({ $0[path] }) {
            return cached
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let resolved = repositoryName(forWorktree: folder) ?? folder.lastPathComponent.nonEmpty
        cache.withLock { entries in
            if entries.count >= maxCacheEntries { entries.removeAll(keepingCapacity: true) }
            entries[path] = resolved
        }
        return resolved
    }

    static func clearCache() {
        cache.withLock { $0.removeAll(keepingCapacity: false) }
    }

    private static func repositoryName(forWorktree folder: URL) -> String? {
        // A linked worktree has a `.git` file: `gitdir: <repo>/.git/worktrees/<name>`.
        guard let gitFile = try? String(contentsOf: folder.appendingPathComponent(".git"), encoding: .utf8),
              let line = gitFile.split(whereSeparator: \.isNewline).first(where: { $0.lowercased().hasPrefix("gitdir:") })
        else { return nil }
        let gitDir = URL(fileURLWithPath: String(line.dropFirst("gitdir:".count)).nonEmpty ?? "", relativeTo: folder)
            .standardizedFileURL
        let commonDir = (try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8))?.nonEmpty
            .map { URL(fileURLWithPath: $0, relativeTo: gitDir).standardizedFileURL }
        if let commonDir {
            let name = commonDir.lastPathComponent
            return name == ".git" ? commonDir.deletingLastPathComponent().lastPathComponent : name.replacingOccurrences(of: ".git", with: "")
        }
        guard let marker = gitDir.path.range(of: "/.git/worktrees/", options: .backwards) else { return nil }
        return URL(fileURLWithPath: String(gitDir.path[..<marker.lowerBound])).lastPathComponent.nonEmpty
    }
}
