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
        let needle = search.nonEmpty.map(ActivitySearchNeedle.init)
        let dateCutoff = date.cutoff(now: now, calendar: calendar)
        let projectMatches = project.map { $0 == Self.projectKey(group.root) } ?? true
        return matchesContext(session, projectMatches: projectMatches, dateCutoff: dateCutoff, needle: needle, searchIndex: nil)
    }

    fileprivate func matchesContext(
        _ session: AgentSession,
        projectMatches: Bool,
        dateCutoff: Date?,
        needle: ActivitySearchNeedle?,
        searchIndex: ActivitySearchIndex?
    ) -> Bool {
        guard projectMatches,
              provider.map({ $0 == session.provider }) ?? true,
              dateCutoff.map({ session.updatedAt >= $0 }) ?? true else { return false }
        guard let needle else { return true }
        if let searchIndex { return searchIndex.matches(session, needle: needle) }
        return Self.matchesSearch(session, needle: needle)
    }

    func matches(_ session: AgentSession, in group: SessionGroup, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        status.matches(session) && matchesContext(session, in: group, now: now, calendar: calendar)
    }

    /// Groups with at least one match, each cut down to its root and matching members, by project.
    func sections(_ groups: [SessionGroup], now: Date = Date(), calendar: Calendar = .current) -> [ProjectSection] {
        filterGroups(groups, now: now, calendar: calendar).sections
    }

    /// Single-pass filter returning grouped project sections, context-only root IDs, and header counts.
    func filterGroups(
        _ groups: [SessionGroup],
        now: Date = Date(),
        calendar: Calendar = .current,
        searchIndex: ActivitySearchIndex? = nil
    ) -> (sections: [ProjectSection], contextOnly: Set<String>, activeCount: Int, attentionCount: Int) {
        let dateCutoff = date.cutoff(now: now, calendar: calendar)
        let needle = search.nonEmpty.map(ActivitySearchNeedle.init)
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
                let inContext = matchesContext(
                    member, projectMatches: projectMatches, dateCutoff: dateCutoff,
                    needle: needle, searchIndex: searchIndex
                )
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
        guard !needle.isEmpty else { return false }
        return matchesSearch(session, needle: ActivitySearchNeedle(needle))
    }

    static func matchesSearch(_ session: AgentSession, needle: ActivitySearchNeedle) -> Bool {
        if needle.matches(field: session.task)
            || needle.matches(field: session.activity)
            || session.projectName.map({ needle.matches(field: $0) }) == true
            || session.cwd.map({ needle.matches(field: $0) }) == true
            || needle.matches(field: session.provider.displayName)
            || session.agentRole.map({ needle.matches(field: $0) }) == true
            || session.plan?.title.map({ needle.matches(field: $0) }) == true {
            return true
        }
        if session.recentFiles.contains(where: { needle.matches(field: $0) }) { return true }
        if session.events.contains(where: { needle.matches(field: $0.activity) }) { return true }
        if session.plan?.steps.contains(where: { needle.matches(field: $0.title) }) == true { return true }
        for workflow in session.workflows {
            if needle.matches(field: workflow.title)
                || workflow.steps.contains(where: { needle.matches(field: $0.title) }) {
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
        calendar: Calendar = .current,
        searchIndex: ActivitySearchIndex? = nil
    ) {
        let filtered = query.filterGroups(userGroups, now: now, calendar: calendar, searchIndex: searchIndex)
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
