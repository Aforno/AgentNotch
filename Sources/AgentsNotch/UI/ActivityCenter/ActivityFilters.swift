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

    func includes(_ date: Date, now: Date = Date()) -> Bool {
        switch self {
        case .all: true
        case .today: date >= Calendar.current.startOfDay(for: now)
        case .week: date >= now.addingTimeInterval(-7 * 86_400)
        }
    }
}

/// Session groups sharing a project, as the grouped sidebar shows them.
struct ProjectSection: Identifiable {
    let id: String
    let title: String
    let groups: [SessionGroup]
}

/// Every Activity Center filter. Sections and counts are derived per render:
/// history holds at most a week of sessions.
struct ActivityQuery {
    var search = ""
    var provider: AgentProvider?
    var status = StatusFilter.all
    var project: String?
    var date = DateFilter.all

    var isFiltered: Bool { provider != nil || status != .all || project != nil || date != .all }

    /// Matches every filter except status, so the header counts match the list their chips produce.
    func matchesContext(_ session: AgentSession, in group: SessionGroup) -> Bool {
        let query = search.trimmingCharacters(in: .whitespaces)
        return (provider.map { $0 == session.provider } ?? true)
            && (project.map { $0 == Self.projectKey(group.root) } ?? true)
            && date.includes(session.updatedAt)
            && (query.isEmpty || session.searchText.localizedCaseInsensitiveContains(query))
    }

    func matches(_ session: AgentSession, in group: SessionGroup) -> Bool {
        status.matches(session) && matchesContext(session, in: group)
    }

    /// Groups with at least one match, each cut down to its root and matching members, by project.
    func sections(_ groups: [SessionGroup]) -> [ProjectSection] {
        let matching = groups.compactMap { group -> SessionGroup? in
            let members = group.members.enumerated().filter { $0.offset == 0 || matches($0.element, in: group) }.map(\.element)
            return members.count > 1 || matches(group.root, in: group) ? SessionGroup(members: members) : nil
        }
        return Dictionary(grouping: matching) { Self.projectKey($0.root) }
            .map { key, groups in ProjectSection(id: key, title: Self.projectTitle(groups[0].root), groups: groups) }
            .sorted { ($0.groups[0].updatedAt, $0.id) > ($1.groups[0].updatedAt, $1.id) }
    }

    static func projectKey(_ root: AgentSession) -> String { root.cwd ?? root.provider.rawValue }
    static func projectTitle(_ root: AgentSession) -> String { root.projectName ?? root.provider.displayName }
}

private extension AgentSession {
    var searchText: String {
        var fields: [String] = [task, activity, cwd ?? "", provider.displayName, agentRole ?? "", plan?.title ?? ""]
        fields.append(contentsOf: recentFiles)
        fields.append(contentsOf: events.map(\.activity))
        if let plan { fields.append(contentsOf: plan.steps.map(\.title)) }
        for workflow in workflows {
            fields.append(workflow.title)
            fields.append(contentsOf: workflow.steps.map(\.title))
        }
        return fields.joined(separator: " ")
    }
}
