import Foundation

enum StatusFilter: String, CaseIterable, Identifiable {
    case all, active, attention, completed, failed

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    func matches(_ session: AgentSession) -> Bool {
        switch self {
        case .all: true
        case .active: session.isActive
        case .attention: session.state == .waitingForUser
        case .completed: session.state == .completed
        case .failed: session.state == .failed
        }
    }
}

enum DateFilter: String, CaseIterable, Identifiable {
    case all, today, week

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "Any time"
        case .today: "Today"
        case .week: "Last 7 days"
        }
    }

    /// Computes the lower bound once so filter passes never call `Calendar.startOfDay` inside a loop.
    func cutoff(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .all: nil
        case .today: calendar.startOfDay(for: now)
        case .week: now.addingTimeInterval(-7 * 86_400)
        }
    }

    func includes(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let cutoff = cutoff(now: now, calendar: calendar) else { return true }
        return date >= cutoff
    }
}

/// Session groups sharing a project, as the grouped sidebar shows them.
struct ProjectSection: Identifiable {
    let id: String
    let title: String
    let groups: [SessionGroup]
}

/// Disambiguated project option for the Activity Center filter menu.
struct ActivityProjectOption: Equatable, Identifiable {
    let key: String
    let title: String
    var id: String { key }
}

/// Every filter shared by the Activity Center sidebar and its header counts.
struct ActivityQuery: Equatable {
    var search = ""
    var provider: AgentProvider?
    var status = StatusFilter.all
    var project: String?
    var date = DateFilter.all

    var isFiltered: Bool { search.nonEmpty != nil || provider != nil || status != .all || project != nil || date != .all }

    /// Matches every filter except status, so the header counts match the list their chips produce.
    func matchesContext(_ session: AgentSession, in group: SessionGroup, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let needle = search.nonEmpty ?? ""
        let dateCutoff = date.cutoff(now: now, calendar: calendar)
        let projectMatches = project.map { $0 == Self.projectKey(group.root) } ?? true
        return matchesContext(session, projectMatches: projectMatches, dateCutoff: dateCutoff, needle: needle)
    }

    fileprivate func matchesContext(_ session: AgentSession, projectMatches: Bool, dateCutoff: Date?, needle: String) -> Bool {
        projectMatches
            && (provider.map { $0 == session.provider } ?? true)
            && (dateCutoff.map { session.updatedAt >= $0 } ?? true)
            && (needle.isEmpty || Self.matchesSearch(session, needle: needle))
    }

    func matches(_ session: AgentSession, in group: SessionGroup, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        status.matches(session) && matchesContext(session, in: group, now: now, calendar: calendar)
    }

    /// Groups with at least one match, each cut down to its root and matching members, by project.
    func sections(_ groups: [SessionGroup], now: Date = Date(), calendar: Calendar = .current) -> [ProjectSection] {
        filterGroups(groups, now: now, calendar: calendar).sections
    }

    /// Single-pass filter returning grouped project sections, context-only root IDs, and header counts.
    fileprivate func filterGroups(
        _ groups: [SessionGroup],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (sections: [ProjectSection], contextOnly: Set<String>, activeCount: Int, attentionCount: Int) {
        let dateCutoff = date.cutoff(now: now, calendar: calendar)
        let needle = search.nonEmpty ?? ""
        var groupedMatches: [String: [SessionGroup]] = [:]
        var contextOnly = Set<String>()
        var activeCount = 0
        var attentionCount = 0

        for group in groups {
            let projectKey = Self.projectKey(group.root)
            let projectMatches = project.map { $0 == projectKey } ?? true
            var keptMembers: [AgentSession] = []
            keptMembers.reserveCapacity(group.members.count)
            var rootMatched = false

            for (offset, member) in group.members.enumerated() {
                let inContext = matchesContext(member, projectMatches: projectMatches, dateCutoff: dateCutoff, needle: needle)
                if inContext {
                    if member.isActive { activeCount += 1 }
                    if member.state == .waitingForUser { attentionCount += 1 }
                }
                let matched = inContext && status.matches(member)
                if offset == 0 {
                    rootMatched = matched
                    keptMembers.append(member)
                } else if matched {
                    keptMembers.append(member)
                }
            }

            if keptMembers.count > 1 || rootMatched {
                if !rootMatched { contextOnly.insert(group.root.id) }
                groupedMatches[projectKey, default: []].append(SessionGroup(members: keptMembers))
            }
        }

        let sections = groupedMatches
            .map { key, groups in ProjectSection(id: key, title: Self.projectTitle(groups[0].root), groups: groups) }
            .sorted { ($0.groups[0].updatedAt, $0.id) > ($1.groups[0].updatedAt, $1.id) }
        return (sections, contextOnly, activeCount, attentionCount)
    }

    /// Short-circuit field search avoiding full array/string concatenation per session.
    static func matchesSearch(_ session: AgentSession, needle: String) -> Bool {
        if session.task.localizedCaseInsensitiveContains(needle)
            || session.activity.localizedCaseInsensitiveContains(needle)
            || (session.projectName?.localizedCaseInsensitiveContains(needle) == true)
            || (session.cwd?.localizedCaseInsensitiveContains(needle) == true)
            || session.provider.displayName.localizedCaseInsensitiveContains(needle)
            || (session.agentRole?.localizedCaseInsensitiveContains(needle) == true)
            || (session.plan?.title?.localizedCaseInsensitiveContains(needle) == true) {
            return true
        }
        if session.recentFiles.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) { return true }
        if session.events.contains(where: { $0.activity.localizedCaseInsensitiveContains(needle) }) { return true }
        if session.plan?.steps.contains(where: { $0.title.localizedCaseInsensitiveContains(needle) }) == true { return true }
        for workflow in session.workflows {
            if workflow.title.localizedCaseInsensitiveContains(needle)
                || workflow.steps.contains(where: { $0.title.localizedCaseInsensitiveContains(needle) }) {
                return true
            }
        }
        return false
    }

    static func projectKey(_ root: AgentSession) -> String { root.cwd ?? root.provider.rawValue }
    static func projectTitle(_ root: AgentSession) -> String { root.projectName ?? root.provider.displayName }

    /// Every project in history; same-named projects are told apart by path.
    static func projects(from groups: [SessionGroup]) -> [ActivityProjectOption] {
        var roots: [String: AgentSession] = [:]
        for group in groups {
            let key = projectKey(group.root)
            if roots[key] == nil { roots[key] = group.root }
        }
        let titles = roots.mapValues(projectTitle)
        let counts = Dictionary(titles.values.map { ($0, 1) }, uniquingKeysWith: +)
        return titles.map { key, title in
            let label = counts[title, default: 0] > 1
                ? "\(title) — \((key as NSString).abbreviatingWithTildeInPath)"
                : title
            return ActivityProjectOption(key: key, title: label)
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
}

/// Keeps the sidebar, keyboard navigation and selection in the same display order.
struct ActivityRows {
    let sections: [ProjectSection]
    let sessions: [AgentSession]
    let expanded: Set<String>
    private let contextOnly: Set<String>

    init(
        _ groups: [SessionGroup],
        query: ActivityQuery,
        grouped: Bool,
        expanded: Set<String> = [],
        collapsedMatches: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        let filtered = query.filterGroups(groups, now: now, calendar: calendar)
        self.init(
            sections: filtered.sections,
            contextOnly: filtered.contextOnly,
            query: query,
            grouped: grouped,
            expanded: expanded,
            collapsedMatches: collapsedMatches
        )
    }

    fileprivate init(
        sections: [ProjectSection],
        contextOnly: Set<String>,
        query: ActivityQuery,
        grouped: Bool,
        expanded: Set<String>,
        collapsedMatches: Set<String>
    ) {
        self.sections = sections
        self.contextOnly = contextOnly
        let groups = sections.flatMap(\.groups)
        if grouped {
            let open = query.isFiltered ? Set(groups.map(\.id)).subtracting(collapsedMatches) : expanded
            self.expanded = open
            sessions = groups.flatMap { open.contains($0.id) ? $0.members : [$0.root] }
        } else {
            self.expanded = []
            sessions = groups.flatMap(\.members).filter { !contextOnly.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// Keep a matching selection across filters, otherwise prefer a visible hit over its parent.
    func preferredSelection(keeping id: String?) -> String? {
        if let id, !contextOnly.contains(id), sessions.contains(where: { $0.id == id }) { return id }
        if let id, contextOnly.contains(id), expanded.contains(id),
           let group = sections.lazy.flatMap(\.groups).first(where: { $0.id == id }),
           let child = group.members.dropFirst().first { return child.id }
        return sessions.first { !contextOnly.contains($0.id) }?.id ?? sessions.first?.id
    }
}

/// Complete derived view data for Activity Center computed in a single pass.
struct ActivitySnapshot {
    let rows: ActivityRows
    let activeCount: Int
    let attentionCount: Int
    let visibleSessionCount: Int
    let projects: [ActivityProjectOption]
    let projectKeys: [String]
    let sessionIDs: [String]
    let sessionByID: [String: AgentSession]

    init(
        userGroups: [SessionGroup],
        visibleSessionCount: Int? = nil,
        projects: [ActivityProjectOption]? = nil,
        projectKeys: [String]? = nil,
        query: ActivityQuery,
        grouped: Bool,
        expanded: Set<String> = [],
        collapsedMatches: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) {
        let filtered = query.filterGroups(userGroups, now: now, calendar: calendar)
        let rows = ActivityRows(
            sections: filtered.sections,
            contextOnly: filtered.contextOnly,
            query: query,
            grouped: grouped,
            expanded: expanded,
            collapsedMatches: collapsedMatches
        )
        let resolvedProjects = projects ?? ActivityQuery.projects(from: userGroups)
        let resolvedProjectKeys = projectKeys ?? resolvedProjects.map(\.key)
        let resolvedVisibleCount = visibleSessionCount ?? userGroups.reduce(0) { total, group in
            total + group.members.count { !$0.isInternalHelper }
        }
        var byID: [String: AgentSession] = [:]
        byID.reserveCapacity(rows.sessions.count)
        var ids: [String] = []
        ids.reserveCapacity(rows.sessions.count)
        for session in rows.sessions {
            byID[session.id] = session
            ids.append(session.id)
        }
        self.rows = rows
        activeCount = filtered.activeCount
        attentionCount = filtered.attentionCount
        self.visibleSessionCount = resolvedVisibleCount
        self.projects = resolvedProjects
        self.projectKeys = resolvedProjectKeys
        sessionIDs = ids
        sessionByID = byID
    }
}

/// Two-level memoization cache for Activity Center:
/// 1. Store-derived `userGroups`, `projects`, and `visibleSessionCount` recompute only when `store.groups` changes.
/// 2. Query-derived `rows` and header counts recompute only when store groups or filter/disclosure inputs change.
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

    private var lastQueryKey: QueryKey?
    private var cachedSnapshot: ActivitySnapshot?

    private(set) var groupsComputations = 0
    private(set) var snapshotComputations = 0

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
            calendar: calendar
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
