import Darwin
import Foundation

/// Pre-folded search query prepared once per filter pass.
struct ActivitySearchNeedle {
    let raw: String
    let foldedUTF8: ContiguousArray<UInt8>
    let isASCII: Bool

    init(_ raw: String) {
        self.raw = raw
        let ascii = raw.utf8.allSatisfy { $0 < 0x80 }
        isASCII = ascii
        if ascii {
            var bytes = ContiguousArray<UInt8>()
            bytes.reserveCapacity(raw.utf8.count)
            for byte in raw.utf8 {
                bytes.append((byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte)
            }
            foldedUTF8 = bytes
        } else {
            let folded = raw.folding(options: .caseInsensitive, locale: .current).precomposedStringWithCanonicalMapping
            foldedUTF8 = ContiguousArray(folded.utf8)
        }
    }

    /// Fast case-insensitive match against a single field (used by standalone `ActivityQuery.matchesSearch`).
    func matches(field: String) -> Bool {
        guard !field.isEmpty, !foldedUTF8.isEmpty else { return false }
        if isASCII, field.utf8.allSatisfy({ $0 < 0x80 }) {
            return Self.asciiContainsCaseInsensitive(field, lowerNeedle: foldedUTF8)
        }
        return field.localizedCaseInsensitiveContains(raw)
    }

    /// Substring match against a pre-folded UTF-8 haystack using Darwin `memmem`.
    func matches(foldedHaystack: ContiguousArray<UInt8>) -> Bool {
        let needleCount = foldedUTF8.count
        guard needleCount > 0, foldedHaystack.count >= needleCount else { return false }
        return foldedHaystack.withUnsafeBufferPointer { haystackBuf in
            foldedUTF8.withUnsafeBufferPointer { needleBuf in
                guard let hBase = haystackBuf.baseAddress, let nBase = needleBuf.baseAddress else { return false }
                return memmem(hBase, haystackBuf.count, nBase, needleCount) != nil
            }
        }
    }

    private static func asciiContainsCaseInsensitive(_ haystack: String, lowerNeedle: ContiguousArray<UInt8>) -> Bool {
        let needleCount = lowerNeedle.count
        let hayUTF8 = haystack.utf8
        guard hayUTF8.count >= needleCount else { return false }
        let fastResult = hayUTF8.withContiguousStorageIfAvailable { hay -> Bool in
            let limit = hay.count - needleCount
            let first = lowerNeedle[0]
            var index = 0
            while index <= limit {
                let raw = hay[index]
                let lower = (raw >= 0x41 && raw <= 0x5A) ? (raw | 0x20) : raw
                if lower == first {
                    var offset = 1
                    while offset < needleCount {
                        let ch = hay[index + offset]
                        let chLower = (ch >= 0x41 && ch <= 0x5A) ? (ch | 0x20) : ch
                        if chLower != lowerNeedle[offset] { break }
                        offset += 1
                    }
                    if offset == needleCount { return true }
                }
                index += 1
            }
            return false
        }
        if let fastResult { return fastResult }
        let hayBytes = ContiguousArray(hayUTF8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 })
        return hayBytes.withUnsafeBufferPointer { h in
            lowerNeedle.withUnsafeBufferPointer { n in
                guard let hBase = h.baseAddress, let nBase = n.baseAddress else { return false }
                return memmem(hBase, h.count, nBase, needleCount) != nil
            }
        }
    }
}

/// Lazy per-session pre-folded search text cache owned by `ActivityCenterCache`.
/// Incurs zero work when Activity Center is closed or when no search query is active.
struct ActivitySearchIndex {
    private struct Stamp: Equatable {
        let updatedAt: Date
        let eventCount: Int
        let latestEventID: UUID?
        let latestEventActivity: String?
        let task: String
        let activity: String
        let projectName: String?
        let cwd: String?
        let provider: AgentProvider
        let agentRole: String?
        let recentFilesCount: Int
        let latestRecentFile: String?
        let planUpdatedAt: Date?
        let planTitle: String?
        let planStepCount: Int
        let workflowCount: Int
        let latestWorkflowUpdatedAt: Date?
        let latestWorkflowTitle: String?

        init(_ session: AgentSession) {
            updatedAt = session.updatedAt
            eventCount = session.events.count
            latestEventID = session.events.first?.id
            latestEventActivity = session.events.first?.activity
            task = session.task
            activity = session.activity
            projectName = session.projectName
            cwd = session.cwd
            provider = session.provider
            agentRole = session.agentRole
            recentFilesCount = session.recentFiles.count
            latestRecentFile = session.recentFiles.first
            planUpdatedAt = session.plan?.updatedAt
            planTitle = session.plan?.title
            planStepCount = session.plan?.steps.count ?? 0
            workflowCount = session.workflows.count
            latestWorkflowUpdatedAt = session.workflows.first?.updatedAt
            latestWorkflowTitle = session.workflows.first?.title
        }
    }

    private struct Entry {
        let stamp: Stamp
        let foldedUTF8: ContiguousArray<UInt8>
    }

    private var entries: [String: Entry] = [:]
    private var syncedWithCurrentGroups = false
    private(set) var indexBuilds = 0

    var count: Int { entries.count }

    mutating func invalidateGroups(visibleSessionCount: Int) {
        syncedWithCurrentGroups = false
        if visibleSessionCount == 0 || (!entries.isEmpty && visibleSessionCount * 2 + 64 < entries.count) {
            entries.removeAll()
        }
    }

    /// Ensures every session in `groups` has an up-to-date folded search buffer and evicts removed IDs.
    mutating func sync(with groups: [SessionGroup], capacity: Int) {
        guard !syncedWithCurrentGroups else { return }
        var liveIDs = Set<String>()
        liveIDs.reserveCapacity(capacity)
        for group in groups {
            for session in group.members {
                liveIDs.insert(session.id)
                let stamp = Stamp(session)
                if let existing = entries[session.id], existing.stamp == stamp { continue }
                indexBuilds += 1
                entries[session.id] = Entry(stamp: stamp, foldedUTF8: Self.buildFoldedUTF8(for: session))
            }
        }
        if entries.count > liveIDs.count {
            entries = entries.filter { liveIDs.contains($0.key) }
        }
        syncedWithCurrentGroups = true
    }

    func matches(_ session: AgentSession, needle: ActivitySearchNeedle) -> Bool {
        if let entry = entries[session.id] {
            return needle.matches(foldedHaystack: entry.foldedUTF8)
        }
        return ActivityQuery.matchesSearch(session, needle: needle)
    }

    static func buildFoldedUTF8(for session: AgentSession) -> ContiguousArray<UInt8> {
        var buffer = ContiguousArray<UInt8>()
        buffer.reserveCapacity(256)
        appendFolded(session.task, to: &buffer)
        appendFolded(session.activity, to: &buffer)
        if let projectName = session.projectName { appendFolded(projectName, to: &buffer) }
        if let cwd = session.cwd { appendFolded(cwd, to: &buffer) }
        appendFolded(session.provider.displayName, to: &buffer)
        if let agentRole = session.agentRole { appendFolded(agentRole, to: &buffer) }
        if let plan = session.plan {
            if let title = plan.title { appendFolded(title, to: &buffer) }
            for step in plan.steps { appendFolded(step.title, to: &buffer) }
        }
        for file in session.recentFiles { appendFolded(file, to: &buffer) }
        for event in session.events { appendFolded(event.activity, to: &buffer) }
        for workflow in session.workflows {
            appendFolded(workflow.title, to: &buffer)
            for step in workflow.steps { appendFolded(step.title, to: &buffer) }
        }
        return buffer
    }

    private static func appendFolded(_ text: String, to buffer: inout ContiguousArray<UInt8>) {
        guard !text.isEmpty else { return }
        if !buffer.isEmpty { buffer.append(0) }
        var isASCII = true
        for byte in text.utf8 where byte >= 0x80 {
            isASCII = false
            break
        }
        if isASCII {
            buffer.reserveCapacity(buffer.count + text.utf8.count)
            for byte in text.utf8 {
                buffer.append((byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte)
            }
        } else {
            let folded = text.folding(options: .caseInsensitive, locale: .current).precomposedStringWithCanonicalMapping
            buffer.append(contentsOf: folded.utf8)
        }
    }
}

/// Two-level memoization cache for Activity Center:
/// 1. Store-derived `userGroups`, `projects`, and `visibleSessionCount` recompute only when `store.groups` changes.
/// 2. Query-derived `rows` and header counts recompute only when store groups or filter/disclosure inputs change,
///    using a lazy per-session pre-folded search index so cold search keystrokes avoid per-field ICU collation.
@MainActor
final class ActivityCenterCache {
    private struct QueryKey: Equatable {
        let query: ActivityQuery
        let grouped: Bool
        let expanded: Set<String>
        let collapsedMatches: Set<String>
        let dateBucket: Int?
    }

    /// Monotonic `store.version` when keyed by `SessionStore`, or CoW buffer fallback for standalone callers.
    private var lastVersion: UInt64?
    private var lastRawGroups: [SessionGroup]?
    private var cachedUserGroups: [SessionGroup] = []
    private var cachedVisibleSessionCount = 0
    private var cachedProjects: [ActivityProjectOption] = []
    private var cachedProjectKeys: [String] = []
    private var searchIndex = ActivitySearchIndex()

    private var lastQueryKey: QueryKey?
    private var cachedSnapshot: ActivitySnapshot?

    private(set) var groupsComputations = 0
    private(set) var snapshotComputations = 0
    var searchIndexBuilds: Int { searchIndex.indexBuilds }
    var searchIndexCount: Int { searchIndex.count }

    func snapshot(
        for rawGroups: [SessionGroup], version: UInt64? = nil, query: ActivityQuery, grouped: Bool,
        expanded: Set<String>, collapsedMatches: Set<String>, now: Date = Date(), calendar: Calendar = .current
    ) -> ActivitySnapshot {
        let sameGroups: Bool = if let version {
            lastVersion == version
        } else {
            lastVersion == nil && (lastRawGroups.map { Self.isSameBuffer($0, rawGroups) } ?? false)
        }
        if !sameGroups {
            groupsComputations += 1
            lastVersion = version
            lastRawGroups = version == nil ? rawGroups : nil
            let userGroups = rawGroups.filter { !$0.root.isInternalHelper }
            cachedUserGroups = userGroups
            cachedVisibleSessionCount = userGroups.reduce(0) { total, group in
                total + group.members.count { !$0.isInternalHelper }
            }
            let projects = ActivityQuery.projects(from: userGroups)
            cachedProjects = projects
            cachedProjectKeys = projects.map(\.key)
            searchIndex.invalidateGroups(visibleSessionCount: cachedVisibleSessionCount)
            cachedSnapshot = nil
        }

        let dateBucket: Int? = switch query.date {
        case .all: nil
        case .today: Int(calendar.startOfDay(for: now).timeIntervalSinceReferenceDate)
        case .week: Int(now.timeIntervalSinceReferenceDate / 60)
        }
        let queryKey = QueryKey(
            query: query,
            grouped: grouped,
            expanded: expanded,
            collapsedMatches: collapsedMatches,
            dateBucket: dateBucket
        )
        if sameGroups, lastQueryKey == queryKey, let cachedSnapshot {
            return cachedSnapshot
        }

        let activeSearchIndex: ActivitySearchIndex?
        if query.search.nonEmpty != nil {
            searchIndex.sync(with: cachedUserGroups, capacity: cachedVisibleSessionCount)
            activeSearchIndex = searchIndex
        } else {
            activeSearchIndex = nil
        }

        snapshotComputations += 1
        let snapshot = ActivitySnapshot(
            userGroups: cachedUserGroups,
            visibleSessionCount: cachedVisibleSessionCount,
            projects: cachedProjects,
            projectKeys: cachedProjectKeys,
            query: query,
            grouped: grouped,
            expanded: expanded,
            collapsedMatches: collapsedMatches,
            now: now,
            calendar: calendar,
            searchIndex: activeSearchIndex
        )
        lastQueryKey = queryKey
        cachedSnapshot = snapshot
        return snapshot
    }

    private static func isSameBuffer(_ lhs: [SessionGroup], _ rhs: [SessionGroup]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer(\.baseAddress) == rhs.withUnsafeBufferPointer(\.baseAddress)
    }
}
