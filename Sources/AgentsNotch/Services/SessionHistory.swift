import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let sqliteMagicHeader = Data("SQLite format 3\0".utf8)

/// Session history persisted in SQLite (WAL mode) with incremental session upserts
/// and automatic one-time migration from legacy `sessions-v2.json`.
/// Unreadable files are moved aside, never overwritten.
struct SessionHistory: Sendable {
    enum Failure: LocalizedError {
        case sqlite(code: Int32, message: String)
        case corruptRow

        var errorDescription: String? {
            switch self {
            case let .sqlite(_, message): message
            case .corruptRow: "Session history row is unreadable."
            }
        }
    }

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentNotch/sessions-v3.sqlite")
    }

    let url: URL
    let legacyURL: URL?
    private var importingURL: URL? { legacyURL?.appendingPathExtension("importing") }

    init(url: URL = Self.defaultURL, legacyURL: URL? = nil) {
        self.url = url
        if let legacyURL {
            self.legacyURL = legacyURL
        } else if url.lastPathComponent == "sessions-v3.sqlite" {
            self.legacyURL = url.deletingLastPathComponent().appendingPathComponent("sessions-v2.json")
        } else {
            self.legacyURL = nil
        }
    }

    /// Returns the retention window for finished sessions, or nil when retention is set to Forever (`<= 0`).
    static func retention(days: Int) -> TimeInterval? {
        guard days > 0 else { return nil }
        return TimeInterval(min(days, 365) * 86_400)
    }

    func load() throws -> (sessions: [AgentSession], notice: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return try migrateLegacyIfPresent()
        }
        guard try hasValidSQLiteHeader(at: url) else {
            return try recoverCorruptDatabase(at: url)
        }
        do {
            let (sessions, imported) = try readAllSessions()
            if imported { return (sessions, finishMigration()) }
            if sessions.isEmpty { return try migrateLegacyIfPresent() }
            return (sessions, nil)
        } catch let Failure.sqlite(code, _) where code == SQLITE_CORRUPT || code == SQLITE_NOTADB {
            return try recoverCorruptDatabase(at: url)
        } catch is DecodingError {
            return try recoverCorruptDatabase(at: url)
        } catch Failure.corruptRow {
            return try recoverCorruptDatabase(at: url)
        }
    }

    /// Replaces the full persisted table with `sessions` in a single transaction.
    func save(_ sessions: [AgentSession], importing: Bool = false) throws {
        try prepareDirectory()
        let db = try openDatabase(create: true)
        defer {
            sqlite3_close_v2(db)
            setDatabasePermissions()
        }
        if importing { try execute(db, "PRAGMA synchronous = FULL;") }
        try execute(db, "BEGIN IMMEDIATE TRANSACTION;")
        do {
            try ensureSchema(db)
            try execute(db, "DELETE FROM sessions;")
            try upsert(sessions, in: db)
            if importing { try execute(db, "PRAGMA user_version = 3;") }
            try execute(db, "COMMIT;")
        } catch {
            try? execute(db, "ROLLBACK;")
            throw error
        }
    }

    /// Incrementally upserts modified sessions and removes deleted IDs in one transaction.
    func apply(upserts: [AgentSession], deletions: [String]) throws {
        guard !upserts.isEmpty || !deletions.isEmpty else { return }
        try prepareDirectory()
        let db = try openDatabase(create: true)
        defer {
            sqlite3_close_v2(db)
            setDatabasePermissions()
        }
        try ensureSchema(db)
        try execute(db, "BEGIN IMMEDIATE TRANSACTION;")
        do {
            if !upserts.isEmpty { try upsert(upserts, in: db) }
            if !deletions.isEmpty { try delete(deletions, in: db) }
            try execute(db, "COMMIT;")
        } catch {
            try? execute(db, "ROLLBACK;")
            throw error
        }
    }

    private func migrateLegacyIfPresent() throws -> (sessions: [AgentSession], notice: String?) {
        guard let legacyURL, let importingURL else { return ([], nil) }
        let fm = FileManager.default
        // Stage before reading, so the exact file we read stays recoverable until commit.
        // Later writes to sessions-v2.json by a downgraded app remain untouched.
        if !fm.fileExists(atPath: importingURL.path) {
            guard fm.fileExists(atPath: legacyURL.path) else { return ([], nil) }
            try fm.moveItem(at: legacyURL, to: importingURL)
        }
        let data = try Data(contentsOf: importingURL)
        do {
            let sessions = try JSONDecoder().decode([AgentSession].self, from: data)
            try save(sessions, importing: true)
            return (sessions, finishMigration())
        } catch is DecodingError {
            let backup = corruptBackupURL(for: legacyURL)
            try fm.moveItem(at: importingURL, to: backup)
            return ([], "Recovered unreadable session history to \(backup.lastPathComponent).")
        }
    }

    /// Retry cleanup after a crash between COMMIT and unlink without hiding a healthy database.
    private func finishMigration() -> String? {
        guard let importingURL, unlink(importingURL.path) != 0, errno != ENOENT else { return nil }
        let reason = String(cString: strerror(errno))
        return "Could not remove the imported history file \(importingURL.lastPathComponent). \(reason)"
    }

    private func readAllSessions() throws -> (sessions: [AgentSession], imported: Bool) {
        let db = try openDatabase(create: false)
        defer { sqlite3_close_v2(db) }
        guard try hasRow(db, sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sessions'") else {
            return ([], false)
        }
        let imported = try hasRow(db, sql: "SELECT 1 FROM pragma_user_version WHERE user_version >= 3")
        let sql = "SELECT payload FROM sessions ORDER BY updated_at DESC;"
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), db: db)
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var results: [AgentSession] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step, db: db) }
            guard let bytes = sqlite3_column_blob(statement, 0) else { throw Failure.corruptRow }
            let count = Int(sqlite3_column_bytes(statement, 0))
            let payload = Data(bytes: bytes, count: count)
            results.append(try decoder.decode(AgentSession.self, from: payload))
        }
        return (results, imported)
    }

    private func hasRow(_ db: OpaquePointer, sql: String) throws -> Bool {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), db: db)
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        if step == SQLITE_ROW { return true }
        if step == SQLITE_DONE { return false }
        throw sqliteError(step, db: db)
    }

    private func upsert(_ sessions: [AgentSession], in db: OpaquePointer) throws {
        let sql = """
        INSERT INTO sessions (id, updated_at, completed_at, payload)
        VALUES (?1, ?2, ?3, ?4)
        ON CONFLICT(id) DO UPDATE SET
            updated_at = excluded.updated_at,
            completed_at = excluded.completed_at,
            payload = excluded.payload;
        """
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), db: db)
        defer { sqlite3_finalize(statement) }
        let encoder = JSONEncoder()
        for session in sessions {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try check(sqlite3_bind_text(statement, 1, session.id, -1, sqliteTransient), db: db)
            try check(sqlite3_bind_double(statement, 2, session.updatedAt.timeIntervalSince1970), db: db)
            if let completedAt = session.completedAt {
                try check(sqlite3_bind_double(statement, 3, completedAt.timeIntervalSince1970), db: db)
            } else {
                try check(sqlite3_bind_null(statement, 3), db: db)
            }
            let payload = try encoder.encode(session)
            try payload.withUnsafeBytes { bytes in
                try check(sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), sqliteTransient), db: db)
            }
            let step = sqlite3_step(statement)
            guard step == SQLITE_DONE else { throw sqliteError(step, db: db) }
        }
    }

    private func delete(_ ids: [String], in db: OpaquePointer) throws {
        let sql = "DELETE FROM sessions WHERE id = ?1;"
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), db: db)
        defer { sqlite3_finalize(statement) }
        for id in ids {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try check(sqlite3_bind_text(statement, 1, id, -1, sqliteTransient), db: db)
            let step = sqlite3_step(statement)
            guard step == SQLITE_DONE else { throw sqliteError(step, db: db) }
        }
    }

    private func openDatabase(create: Bool) throws -> OpaquePointer {
        let flags = (create ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK, let db = handle else {
            let error = sqliteError(result, db: handle)
            sqlite3_close_v2(handle)
            throw error
        }
        do {
            try execute(db, "PRAGMA busy_timeout = 5000;")
            if create {
                try execute(db, "PRAGMA journal_mode = WAL;")
                try execute(db, "PRAGMA synchronous = NORMAL;")
            }
            return db
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
    }

    private func ensureSchema(_ db: OpaquePointer) throws {
        try execute(db, """
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY NOT NULL,
            updated_at REAL NOT NULL,
            completed_at REAL,
            payload BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_sessions_completed_at
            ON sessions(completed_at)
            WHERE completed_at IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_sessions_updated_at
            ON sessions(updated_at DESC);
        """)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func setDatabasePermissions() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for suffix in ["-wal", "-shm"] {
            let sidecar = url.path + suffix
            if fm.fileExists(atPath: sidecar) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar)
            }
        }
    }

    private func hasValidSQLiteHeader(at fileURL: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        guard let prefix = try handle.read(upToCount: sqliteMagicHeader.count) else { return true }
        return prefix.isEmpty || prefix == sqliteMagicHeader
    }

    private func recoverCorruptDatabase(at fileURL: URL) throws -> (sessions: [AgentSession], notice: String?) {
        let fm = FileManager.default
        let backup = corruptBackupURL(for: fileURL)
        try fm.moveItem(at: fileURL, to: backup)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: fileURL.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.moveItem(at: sidecar, to: URL(fileURLWithPath: backup.path + suffix))
            }
        }
        let notice = "Recovered unreadable session history to \(backup.lastPathComponent)."
        // A crash during the very first write may leave only a partial SQLite header.
        // Import staging now, before a fresh hook can create an unrelated first row.
        guard let importingURL, fm.fileExists(atPath: importingURL.path) else { return ([], notice) }
        let restored = try migrateLegacyIfPresent()
        return (restored.sessions, [notice, restored.notice].compactMap { $0 }.joined(separator: " "))
    }

    private func corruptBackupURL(for fileURL: URL) -> URL {
        let ext = fileURL.pathExtension.nonEmpty ?? "sqlite"
        return fileURL.deletingPathExtension().appendingPathExtension("corrupt-\(UUID()).\(ext)")
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &message)
        if result != SQLITE_OK {
            let text = message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(message)
            throw Failure.sqlite(code: result, message: text)
        }
    }

    private func check(_ code: Int32, db: OpaquePointer) throws {
        guard code == SQLITE_OK else { throw sqliteError(code, db: db) }
    }

    private func sqliteError(_ code: Int32, db: OpaquePointer?) -> Failure {
        let text = db.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(code))
        return Failure.sqlite(code: code, message: text)
    }
}
