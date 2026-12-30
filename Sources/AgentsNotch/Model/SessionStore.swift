import Foundation
import Observation

/// A root session and its subagents, root first, depth-first.
struct SessionGroup: Identifiable, Equatable {
    let members: [AgentSession]
    let isActive: Bool
    let needsAttention: Bool
    let updatedAt: Date

    var root: AgentSession { members[0] }
    var id: String { root.id }

    init(members: [AgentSession]) {
        self.members = members
        isActive = members.contains(where: \.isActive)
        needsAttention = members.contains { $0.state.needsAttention }
        updatedAt = members.dropFirst().reduce(members.first?.updatedAt ?? .distantPast) { max($0, $1.updatedAt) }
    }
}

/// Minimal state required by the collapsed notch island so steady-state tool events
/// do not invalidate collapsed SwiftUI views.
struct CollapsedNotchSummary: Equatable, Sendable {
    struct FinishedAnnouncement: Equatable, Sendable {
        let sessionID: String
        let seq: UInt64
    }

    let activeCount: Int
    let attentionCount: Int
    let collapsedState: AgentState?
    let activeProviders: [AgentProvider]
    let hasActivePrompt: Bool
    let primaryAttentionSessionID: String?
    let primaryFinishedSessionID: String?
    let finishedAnnouncement: FinishedAnnouncement?
    let hasVisibleSessions: Bool

    static let empty = CollapsedNotchSummary(
        activeCount: 0, attentionCount: 0, collapsedState: nil, activeProviders: [], hasActivePrompt: false,
        primaryAttentionSessionID: nil, primaryFinishedSessionID: nil, finishedAnnouncement: nil, hasVisibleSessions: false
    )
}

/// Incremental changes accumulated since the last persistence flush.
struct PersistenceDelta: Sendable {
    let upserts: [AgentSession]
    let deletions: [String]
    var isEmpty: Bool { upserts.isEmpty && deletions.isEmpty }
}

/// Owns every session and shares indexed, cached snapshots across readers.
@Observable
@MainActor
final class SessionStore {
    private(set) var sessions: [AgentSession] = []
    private(set) var groups: [SessionGroup] = []
    private(set) var visibleSessions: [AgentSession] = []
    private(set) var activeSessions: [AgentSession] = []
    private(set) var attentionSessions: [AgentSession] = []
    private(set) var activeProviders: [AgentProvider] = []
    private(set) var userGroups: [SessionGroup] = []
    private(set) var collapsedSummary: CollapsedNotchSummary = .empty
    private(set) var version: UInt64 = 0

    /// Called after every mutation, for persistence and timers.
    @ObservationIgnored var onChange: () -> Void = {}

    @ObservationIgnored private var indexByID: [String: Int] = [:]
    @ObservationIgnored private var childrenByParentID: [String: [AgentSession]] = [:]
    @ObservationIgnored private var groupBySessionID: [String: SessionGroup] = [:]
    @ObservationIgnored private var cachedHasUnknownSessions = false
    @ObservationIgnored private var cachedExitWatchedPIDs: Set<Int32> = []
    @ObservationIgnored private var previousKnownActiveTopLevelIDs: Set<String> = []
    @ObservationIgnored private var dirtySessionIDs: Set<String> = []
    @ObservationIgnored private var deletedSessionIDs: Set<String> = []
    @ObservationIgnored private var immediateFlushRequested = false

    var hasUnknownSessions: Bool { cachedHasUnknownSessions }
    var exitWatchedPIDs: Set<Int32> { cachedExitWatchedPIDs }
    var hasPendingPersistenceDelta: Bool { !dirtySessionIDs.isEmpty || !deletedSessionIDs.isEmpty }

    func session(_ id: String?) -> AgentSession? {
        guard let id else { return nil }
        let all = sessions
        return indexByID[id].map { all[$0] }
    }

    func parent(of session: AgentSession) -> AgentSession? {
        self.session(session.parentSessionId)
    }

    func children(of session: AgentSession) -> [AgentSession] {
        _ = sessions
        return childrenByParentID[session.id] ?? []
    }

    func group(containing id: String) -> SessionGroup? {
        _ = groups
        return groupBySessionID[id]
    }

    func consumeImmediateFlush() -> Bool {
        let pending = immediateFlushRequested
        immediateFlushRequested = false
        return pending
    }

    func consumePersistenceDelta() -> PersistenceDelta {
        let upserts = dirtySessionIDs.compactMap { id in indexByID[id].map { sessions[$0] } }
        let deletions = deletedSessionIDs.compactMap { indexByID[$0] == nil ? $0 : nil }
        dirtySessionIDs.removeAll(keepingCapacity: true)
        deletedSessionIDs.removeAll(keepingCapacity: true)
        return PersistenceDelta(upserts: upserts, deletions: deletions)
    }

    /// Applies one event. Returns false only when it was dropped.
    @discardableResult
    func ingest(_ event: AgentEvent) -> Bool {
        var event = event
        // A future timestamp would make every later event look stale.
        event.timestamp = min(event.timestamp, Date())
        let wasTerminal: Bool
        let isTerminalNow: Bool
        if let index = indexByID[event.sessionId] {
            wasTerminal = sessions[index].state.isTerminal
            sessions[index].apply(event)
            isTerminalNow = sessions[index].state.isTerminal
        } else {
            // A SessionEnd for a session we never saw has nothing to end.
            guard event.hook != .sessionEnd else { return false }
            wasTerminal = false
            let created = AgentSession(event: event)
            isTerminalNow = created.state.isTerminal
            sessions.append(created)
        }
        markDirty(event.sessionId, immediate: !wasTerminal && isTerminalNow)
        commit()
        return true
    }

    /// Installs persisted history. Pending replies died with the old process;
    /// active agents whose process exited are complete; the rest are unverified.
    func restore(_ saved: [AgentSession]) {
        sessions = saved.map { Self.preparedForRestore($0).session }
        previousKnownActiveTopLevelIDs.removeAll(keepingCapacity: true)
        dirtySessionIDs.removeAll(keepingCapacity: true)
        deletedSessionIDs.removeAll(keepingCapacity: true)
        immediateFlushRequested = false
        commit()
    }

    /// Merges restored history with live sessions that arrived before loading finished.
    /// Live sessions always win over persisted snapshots.
    func mergeRestored(_ saved: [AgentSession]) {
        guard !saved.isEmpty else { return }
        let liveIDs = Set(sessions.map(\.id))
        var appended = false
        for item in saved where !liveIDs.contains(item.id) {
            let prepared = Self.preparedForRestore(item)
            sessions.append(prepared.session)
            appended = true
            if prepared.changed { markDirty(prepared.session.id, immediate: prepared.session.state.isTerminal) }
        }
        if appended { commit() }
    }

    func update(_ change: (inout [AgentSession]) -> Void) {
        let before = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        change(&sessions)
        var afterIDs = Set<String>(minimumCapacity: sessions.count)
        for session in sessions {
            afterIDs.insert(session.id)
            if let prior = before[session.id] {
                if prior != session { markDirty(session.id, immediate: !prior.state.isTerminal && session.state.isTerminal) }
            } else {
                markDirty(session.id, immediate: session.state.isTerminal)
            }
        }
        for id in before.keys where !afterIDs.contains(id) { markDeleted(id) }
        commit()
    }

    func removePendingReply(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.pendingReplies.contains { $0.id == id } }) else { return }
        let wasCurrent = sessions[index].pendingReply?.id == id
        sessions[index].pendingReplies.removeAll { $0.id == id }
        if wasCurrent, let next = sessions[index].pendingReply { sessions[index].activity = next.title }
        markDirty(sessions[index].id, immediate: false)
        commit()
    }

    /// Completes sessions still unverified after the reconnect grace period.
    func completeUnknown() {
        guard cachedHasUnknownSessions else { return }
        var changed = false
        for index in sessions.indices where sessions[index].state == .unknown {
            sessions[index].complete(at: sessions[index].updatedAt)
            markDirty(sessions[index].id, immediate: true)
            changed = true
        }
        if changed { commit() }
    }

    /// Cursor skips its end hooks when the terminal closes, so terminal-hosted
    /// Cursor sessions settle when the recorded agent process exits.
    func completeExitedSessions(exitedPID: Int32? = nil) {
        guard !cachedExitWatchedPIDs.isEmpty else { return }
        let now = Date()
        var changed = false
        for index in sessions.indices where Self.isExitWatched(sessions[index]) {
            let exited: Bool = if let exitedPID {
                sessions[index].origin?.processIdentifier == exitedPID
            } else {
                sessions[index].origin?.isRunning == false
            }
            guard exited else { continue }
            sessions[index].complete(at: now)
            markDirty(sessions[index].id, immediate: true)
            changed = true
        }
        if changed { commit() }
    }

    func prune(completedBefore cutoff: Date) {
        let removed = sessions.compactMap { ($0.completedAt ?? .distantFuture) < cutoff ? $0.id : nil }
        guard !removed.isEmpty else { return }
        let removedSet = Set(removed)
        sessions.removeAll { removedSet.contains($0.id) }
        for id in removed { markDeleted(id) }
        commit()
    }

    private func markDirty(_ id: String, immediate: Bool) {
        deletedSessionIDs.remove(id)
        dirtySessionIDs.insert(id)
        if immediate { immediateFlushRequested = true }
    }

    private func markDeleted(_ id: String) {
        dirtySessionIDs.remove(id)
        deletedSessionIDs.insert(id)
        immediateFlushRequested = true
    }

    private func commit() {
        settleChildrenOfFinishedParents()
        sessions.sort(by: Self.ordersSessions)
        rebuildIndicesAndSnapshots()
        version &+= 1
        onChange()
    }

    private func rebuildIndicesAndSnapshots() {
        var byID = Dictionary<String, Int>(minimumCapacity: sessions.count)
        var byParent: [String: [AgentSession]] = [:]
        var hasUnknown = false
        var watchedPIDs = Set<Int32>()
        for (index, session) in sessions.enumerated() {
            byID[session.id] = index
            if let parentID = session.parentSessionId { byParent[parentID, default: []].append(session) }
            if session.state == .unknown { hasUnknown = true }
            if Self.isExitWatched(session), let pid = session.origin?.processIdentifier { watchedPIDs.insert(pid) }
        }
        indexByID = byID
        childrenByParentID = byParent
        cachedHasUnknownSessions = hasUnknown
        cachedExitWatchedPIDs = watchedPIDs

        let builtGroups = makeGroups(ids: Set(byID.keys), children: byParent)
        groups = builtGroups
        var byGroup = Dictionary<String, SessionGroup>(minimumCapacity: sessions.count)
        var hiddenIDs = Set<String>()
        var visibleUserGroups: [SessionGroup] = []
        visibleUserGroups.reserveCapacity(builtGroups.count)
        for group in builtGroups {
            for member in group.members {
                byGroup[member.id] = group
                if group.root.isInternalHelper { hiddenIDs.insert(member.id) }
            }
            if !group.root.isInternalHelper { visibleUserGroups.append(group) }
        }
        groupBySessionID = byGroup
        userGroups = visibleUserGroups

        var visible: [AgentSession] = []
        var active: [AgentSession] = []
        var attention: [AgentSession] = []
        var knownActiveTopLevel = Set<String>()
        var newlyFinished: AgentSession?
        visible.reserveCapacity(sessions.count)
        for session in sessions where !session.isInternalHelper && !hiddenIDs.contains(session.id) {
            visible.append(session)
            if session.isActive {
                active.append(session)
                if session.state == .waitingForUser { attention.append(session) }
                if !session.isSubagent, session.state != .unknown { knownActiveTopLevel.insert(session.id) }
            } else if !session.isSubagent, previousKnownActiveTopLevelIDs.contains(session.id),
                      newlyFinished.map({ session.updatedAt > $0.updatedAt }) ?? true {
                newlyFinished = session
            }
        }
        previousKnownActiveTopLevelIDs = knownActiveTopLevel
        attention.sort { $0.updatedAt > $1.updatedAt }
        visibleSessions = visible
        activeSessions = active
        attentionSessions = attention

        var seenProviders = Set<AgentProvider>()
        let providers = active.sorted { $0.updatedAt > $1.updatedAt }.map(\.provider).filter { seenProviders.insert($0).inserted }
        activeProviders = providers

        let summaryState: AgentState? = active.isEmpty ? nil : !attention.isEmpty ? .waitingForUser
            : active.allSatisfy({ $0.state == .unknown }) ? .unknown : .running
        let newestFinished = visible.filter { !$0.isSubagent && $0.state.isTerminal }.max { $0.updatedAt < $1.updatedAt }?.id
        let announcement = newlyFinished.map {
            CollapsedNotchSummary.FinishedAnnouncement(sessionID: $0.id, seq: (collapsedSummary.finishedAnnouncement?.seq ?? 0) &+ 1)
        } ?? collapsedSummary.finishedAnnouncement
        let nextSummary = CollapsedNotchSummary(
            activeCount: visibleUserGroups.count(where: \.isActive),
            attentionCount: attention.count,
            collapsedState: summaryState,
            activeProviders: providers,
            hasActivePrompt: attention.contains { $0.pendingReply != nil },
            primaryAttentionSessionID: attention.first?.id,
            primaryFinishedSessionID: newestFinished,
            finishedAnnouncement: announcement,
            hasVisibleSessions: !visible.isEmpty
        )
        if collapsedSummary != nextSummary { collapsedSummary = nextSummary }
    }

    /// Session trees, attention first, then active, then most recent.
    private func makeGroups(ids: Set<String>, children: [String: [AgentSession]]) -> [SessionGroup] {
        var visited = Set<String>(minimumCapacity: sessions.count)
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
        let parents = Set(sessions.lazy.filter(\.isActive).compactMap(\.parentSessionId))
        guard !parents.isEmpty, sessions.contains(where: { $0.state.isTerminal && parents.contains($0.id) }) else { return }
        let byID = Dictionary(uniqueKeysWithValues: sessions.enumerated().map { ($0.element.id, $0.offset) })
        let children = Dictionary(grouping: sessions.filter { $0.parentSessionId.map { byID[$0] != nil } == true }) {
            $0.parentSessionId ?? ""
        }
        for group in makeGroups(ids: Set(byID.keys), children: children) where group.members.contains(where: \.state.isTerminal) {
            for member in group.members where member.isActive {
                guard let parentID = member.parentSessionId, let parentIdx = byID[parentID],
                      sessions[parentIdx].state.isTerminal, let index = byID[member.id] else { continue }
                let parent = sessions[parentIdx]
                sessions[index].complete(as: parent.state, at: max(parent.updatedAt, member.updatedAt))
                markDirty(member.id, immediate: true)
            }
        }
    }

    nonisolated private static func preparedForRestore(_ saved: AgentSession) -> (session: AgentSession, changed: Bool) {
        var session = saved
        var changed = !session.pendingReplies.isEmpty
        session.pendingReplies = []
        if session.isActive {
            if session.origin?.processIdentifier != nil, session.origin?.isRunning == false {
                session.complete(at: session.updatedAt)
                changed = true
            }
            if session.isActive {
                let before = session.state
                session.markUnknown()
                if session.state != before { changed = true }
            }
        }
        return (session, changed)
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
