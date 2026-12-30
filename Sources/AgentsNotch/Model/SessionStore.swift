import Foundation
import Observation

/// A root session and its subagents, root first, depth-first.
struct SessionGroup: Identifiable, Equatable {
    let members: [AgentSession]

    var root: AgentSession { members[0] }
    var id: String { root.id }
    var isActive: Bool { members.contains(where: \.isActive) }
    var needsAttention: Bool { members.contains { $0.state.needsAttention } }
    var updatedAt: Date { members.map(\.updatedAt).max() ?? root.updatedAt }
}

/// Owns every session and shares one ordered group snapshot across readers.
@Observable
@MainActor
final class SessionStore {
    private(set) var sessions: [AgentSession] = []
    private(set) var groups: [SessionGroup] = []
    /// Called after every mutation, for persistence and timers.
    @ObservationIgnored var onChange: () -> Void = {}

    func session(_ id: String?) -> AgentSession? {
        sessions.first { $0.id == id }
    }

    /// Applies one event. Returns false only when it was dropped.
    @discardableResult
    func ingest(_ event: AgentEvent) -> Bool {
        var event = event
        // A future timestamp would make every later event look stale.
        event.timestamp = min(event.timestamp, Date())
        if let index = sessions.firstIndex(where: { $0.id == event.sessionId }) {
            sessions[index].apply(event)
        } else {
            // A SessionEnd for a session we never saw has nothing to end.
            guard event.hook != .sessionEnd else { return false }
            sessions.append(AgentSession(event: event))
        }
        commit()
        return true
    }

    /// Installs persisted history. Pending replies died with the old process;
    /// agents whose process exited are complete; the rest are unverified.
    func restore(_ saved: [AgentSession]) {
        sessions = saved.map { saved in
            var session = saved
            session.pendingReplies = []
            if session.origin?.processIdentifier != nil, session.origin?.isRunning == false {
                session.complete(at: session.updatedAt)
            }
            session.markUnknown()
            return session
        }
        commit()
    }

    func update(_ change: (inout [AgentSession]) -> Void) {
        change(&sessions)
        commit()
    }

    func removePendingReply(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.pendingReplies.contains { $0.id == id } }) else { return }
        let wasCurrent = sessions[index].pendingReply?.id == id
        sessions[index].pendingReplies.removeAll { $0.id == id }
        if wasCurrent, let next = sessions[index].pendingReply { sessions[index].activity = next.title }
        commit()
    }

    /// Completes sessions still unverified after the reconnect grace period.
    func completeUnknown() {
        update { sessions in
            for index in sessions.indices where sessions[index].state == .unknown {
                sessions[index].complete(at: sessions[index].updatedAt)
            }
        }
    }

    /// Cursor skips its end hooks when the terminal closes, so terminal-hosted
    /// Cursor sessions settle when the recorded agent process exits.
    func completeExitedSessions() {
        guard sessions.contains(where: { Self.isExitWatched($0) && $0.origin?.isRunning == false }) else { return }
        update { sessions in
            for index in sessions.indices where Self.isExitWatched(sessions[index]) && sessions[index].origin?.isRunning == false {
                sessions[index].complete(at: Date())
            }
        }
    }

    func prune(completedBefore cutoff: Date) {
        guard sessions.contains(where: { ($0.completedAt ?? .distantFuture) < cutoff }) else { return }
        update { $0.removeAll { ($0.completedAt ?? .distantFuture) < cutoff } }
    }

    // MARK: Derived lists

    var visibleSessions: [AgentSession] {
        let hidden = Set(groups.filter(\.root.isInternalHelper).flatMap(\.members).map(\.id))
        return sessions.filter { !$0.isInternalHelper && !hidden.contains($0.id) }
    }

    var activeSessions: [AgentSession] { visibleSessions.filter(\.isActive) }

    /// Waiting sessions, newest first. The first one owns the temporary notch.
    var attentionSessions: [AgentSession] {
        visibleSessions.filter { $0.state == .waitingForUser }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var activeProviders: [AgentProvider] {
        var seen = Set<AgentProvider>()
        return activeSessions.sorted { $0.updatedAt > $1.updatedAt }.map(\.provider).filter { seen.insert($0).inserted }
    }

    var userGroups: [SessionGroup] { groups.filter { !$0.root.isInternalHelper } }

    func group(containing id: String) -> SessionGroup? {
        groups.first { $0.members.contains { $0.id == id } }
    }

    private func commit() {
        settleChildrenOfFinishedParents()
        sessions.sort(by: Self.ordersSessions)
        groups = makeGroups()
        onChange()
    }

    /// Session trees, attention first, then active, then most recent.
    private func makeGroups() -> [SessionGroup] {
        let ids = Set(sessions.map(\.id))
        let children = Dictionary(grouping: sessions.filter { $0.parentSessionId.map(ids.contains) == true }) {
            $0.parentSessionId ?? ""
        }
        var visited = Set<String>()
        func tree(_ session: AgentSession) -> [AgentSession] {
            guard visited.insert(session.id).inserted else { return [] }
            return [session] + (children[session.id] ?? []).flatMap(tree)
        }
        // Natural roots first; cycles from malformed input fall back to any unvisited row.
        let roots = sessions.filter { $0.parentSessionId.map(ids.contains) != true } + sessions
        return roots.map(tree).filter { !$0.isEmpty }.map(SessionGroup.init).sorted(by: Self.ordersGroups)
    }

    /// No subagent stays active under a finished parent, whatever order their events arrived in.
    private func settleChildrenOfFinishedParents() {
        // Only build the pre-settlement trees when a child actually needs to finish.
        let parents = Set(sessions.lazy.filter(\.isActive).compactMap(\.parentSessionId))
        guard !parents.isEmpty, sessions.contains(where: { $0.state.isTerminal && parents.contains($0.id) }) else { return }
        for group in makeGroups() where group.members.contains(where: \.state.isTerminal) {
            for member in group.members where member.isActive {
                guard let parent = session(member.parentSessionId), parent.state.isTerminal,
                      let index = sessions.firstIndex(where: { $0.id == member.id }) else { continue }
                sessions[index].complete(as: parent.state, at: max(parent.updatedAt, member.updatedAt))
            }
        }
    }

    nonisolated private static func isExitWatched(_ session: AgentSession) -> Bool {
        session.isActive && session.provider == .cursor
            && session.origin?.processIdentifier != nil && session.origin?.tty != nil
    }

    nonisolated private static func ordersSessions(_ lhs: AgentSession, _ rhs: AgentSession) -> Bool {
        (lhs.state.needsAttention ? 0 : lhs.isActive ? 1 : 2, rhs.updatedAt, lhs.id)
            < (rhs.state.needsAttention ? 0 : rhs.isActive ? 1 : 2, lhs.updatedAt, rhs.id)
    }

    nonisolated private static func ordersGroups(_ lhs: SessionGroup, _ rhs: SessionGroup) -> Bool {
        (lhs.needsAttention ? 0 : lhs.isActive ? 1 : 2, rhs.updatedAt, lhs.id)
            < (rhs.needsAttention ? 0 : rhs.isActive ? 1 : 2, lhs.updatedAt, rhs.id)
    }
}
