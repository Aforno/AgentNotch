import Foundation

/// Session history on disk. Unreadable files are moved aside, never overwritten.
struct SessionHistory: Sendable {
    let url: URL

    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AgentNotch/sessions-v2.json")) {
        self.url = url
    }

    /// Returns the retention window for finished sessions, or nil when retention is set to Forever (`<= 0`).
    static func retention(days: Int) -> TimeInterval? {
        guard days > 0 else { return nil }
        return TimeInterval(min(days, 365) * 86_400)
    }

    func load() throws -> (sessions: [AgentSession], notice: String?) {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return ([], nil) }
        do {
            return (try JSONDecoder().decode([AgentSession].self, from: data), nil)
        } catch {
            let backup = url.deletingPathExtension().appendingPathExtension("corrupt-\(UUID()).json")
            try FileManager.default.moveItem(at: url, to: backup)
            return ([], "Recovered unreadable session history to \(backup.lastPathComponent).")
        }
    }

    func save(_ sessions: [AgentSession]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(sessions).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
