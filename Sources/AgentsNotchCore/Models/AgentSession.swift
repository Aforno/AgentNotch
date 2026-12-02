import Foundation

public struct AgentSession: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var provider: AgentProvider
    public var task: String
    public var currentActivity: String
    public var state: AgentState
    public var startedAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    public var workingDirectory: String?
    /// Display name for the working copy. Linked git worktrees keep the main
    /// repository name even after their on-disk metadata is removed.
    public private(set) var projectName: String?
    public var recentFiles: [String]
    public var recentEvents: [AgentEvent]
    public var applicationURL: URL?
    public var origin: AgentOrigin?
    public var parentSessionId: String?
    public var agentRole: String?
    public var plan: AgentPlan?
    public var workflows: [AgentWorkflow]
    public var pendingReply: AgentPendingReply?
    public var pendingReplies: [AgentPendingReply]
    /// Sticky Codex index evidence so Open in Codex does not depend on the event ring.
    public var hasOfficialSessionTitle: Bool
    /// Sticky helper classification so an official title or the event ring cannot un-hide it.
    public var isInternalHelper: Bool
    /// Survives event-history eviction so an old Stop cannot settle a newer turn.
    private var latestTurnStartedAt: Date?

    public init(event: AgentEvent) {
        id = event.sessionId
        provider = event.provider
        let initialProjectName = Self.projectName(from: event.workingDirectory)
        task = Self.resolvedTask(
            current: AgentTaskTitle.untitled,
            event: event,
            projectName: initialProjectName
        )
        currentActivity = event.activity?.nonEmpty ?? event.resolvedState.displayName
        state = event.resolvedState
        startedAt = event.timestamp
        updatedAt = event.timestamp
        completedAt = state.isTerminal ? event.timestamp : nil
        workingDirectory = event.workingDirectory?.nonEmpty
        projectName = initialProjectName
        recentFiles = event.file?.nonEmpty.map { [$0] } ?? []
        recentEvents = [event]
        applicationURL = event.applicationURL
        origin = event.origin
        parentSessionId = event.parentSessionId
        agentRole = event.agentRole
        plan = event.plan
        workflows = []
        pendingReply = event.resolvedState == .waitingForUser ? event.pendingReply : nil
        pendingReplies = pendingReply.map { [$0] } ?? []
        hasOfficialSessionTitle = event.hasOfficialSessionTitle
        isInternalHelper = AgentTaskTitle.isInternalHelper(task, provider: provider)
            || event.task.map { AgentTaskTitle.isInternalHelper($0, provider: event.provider) } == true
        latestTurnStartedAt = event.isUserPromptSubmit ? event.timestamp : nil
        applyWorkflowUpdate(event.workflowUpdate, at: event.timestamp)
        reconcilePlanWithTerminalState(at: event.timestamp)
    }

    public var isActive: Bool { state.isActive }
    public var needsAttention: Bool { state.needsAttention }
    public var isSubagent: Bool { parentSessionId != nil }

    /// Title for any surface that names the session. `task` keeps the raw
    /// provider value (image placeholders, markup tags, "Untitled task"), so
    /// fall back to the project before the placeholder.
    public var displayTitle: String {
        AgentTaskTitle.displayable(task) ?? projectName ?? AgentTaskTitle.untitled
    }

    /// Ring-buffer size for per-session event history. The Activity Center
    /// timeline renders from this list, so it bounds how far back the timeline
    /// can reach. Keep the decode path capped at the same value.
    public static let recentEventLimit = 50
    /// How many recent files and workflow runs a session keeps.
    static let historyLimit = 6

    @discardableResult
    public mutating func apply(_ event: AgentEvent) -> Bool {
        if isTerminalBeforeCurrentTurn(event) || shouldIgnoreGrokTurnSettlement(event) {
            recordRecentEvent(event)
            return false
        }

        startedAt = min(startedAt, event.timestamp)
        let advancesCurrentState = advances(to: event)

        // A prompt can arrive after its first tool event. It still establishes
        // the turn boundary even when it cannot replace the newer activity.
        if event.isUserPromptSubmit {
            latestTurnStartedAt = max(latestTurnStartedAt ?? .distantPast, event.timestamp)
        }

        if advancesCurrentState {
            applyAdvancingEvent(event)
        } else {
            mergeNonAdvancingEvent(event)
        }

        if event.hasOfficialSessionTitle {
            hasOfficialSessionTitle = true
        }
        if let incoming = event.task, AgentTaskTitle.isInternalHelper(incoming, provider: event.provider) {
            isInternalHelper = true
        }
        recordRecentEvent(event)
        return advancesCurrentState
    }

    /// Session-time policy: whether `event` may replace the current state.
    /// Each hold is an independently discovered bug; do not change one without
    /// the reducer tests that lock it.
    private func advances(to event: AgentEvent) -> Bool {
        let eventIsTerminal = event.resolvedState.isTerminal
        // Delayed SessionStart is often stamped with Date() when the hook omits
        // a timestamp. Never rewind progressed work to .starting or clear a wait.
        if event.type == .started, !eventIsTerminal, state.isActive,
           state != .starting, state != .unknown
        {
            return false
        }
        // A same-instant event must not hide a prompt that is still waiting.
        if event.timestamp == updatedAt, state == .waitingForUser, !eventIsTerminal,
           !event.explicitlyResumesSession
        {
            return false
        }
        // A terminal session may begin another turn, but only an explicit
        // lifecycle event proves that. Delayed tool, workflow, notification, or
        // file events are history and must never resurrect a completed row.
        if state.isTerminal, !eventIsTerminal, !event.explicitlyResumesSession {
            return false
        }
        // A registered reply may arrive after a concurrent tool event. Its
        // unanswered prompt still needs attention on an active session.
        if event.resolvedState == .waitingForUser, event.pendingReply != nil {
            return true
        }
        // Concurrent ingest can apply a later activity before an earlier
        // completed/failed. Terminal still wins.
        return event.timestamp >= updatedAt || (!state.isTerminal && eventIsTerminal)
    }

    private mutating func applyAdvancingEvent(_ event: AgentEvent) {
        provider = event.provider
        let eventProjectName = resolvedProjectName(for: event.workingDirectory)
        applyTask(from: event, projectName: eventProjectName)
        // Other tools may finish while a permission hook is still blocked.
        // Only reply resolution/disconnect or a terminal event ends that wait.
        let keepsPendingWait = state == .waitingForUser
            && !pendingReplies.isEmpty
            && event.resolvedState.isActive
            && event.resolvedState != .waitingForUser
        if !keepsPendingWait {
            if let activity = event.activity?.nonEmpty { currentActivity = activity }
            state = event.resolvedState
        }
        // Keep session clocks monotonic when an older terminal overrides active.
        updatedAt = max(updatedAt, event.timestamp)
        // Treat empty/whitespace cwd as absent so hook defaults of "" cannot
        // wipe a previously stored absolute path.
        if let directory = event.workingDirectory?.nonEmpty {
            workingDirectory = directory
            projectName = eventProjectName
        }
        applicationURL = event.applicationURL ?? applicationURL
        mergeRelationshipContext(from: event)
        completedAt = state.isTerminal ? event.timestamp : nil

        // Only promote files from events that advance session time so
        // reordered stale file events cannot reshuffle recency.
        if let file = event.file?.nonEmpty {
            recentFiles.removeAll { $0 == file }
            recentFiles.insert(file, at: 0)
            recentFiles = Array(recentFiles.prefix(Self.historyLimit))
        }

        // Plan/workflow follow the same session-time gate as state/files so a
        // reordered stale update_goal or plan snapshot cannot rewrite execution
        // UI while live state stays on a newer event.
        mergePlan(from: event)
        applyWorkflowUpdate(event.workflowUpdate, at: event.timestamp)
        reconcilePlanWithTerminalState(at: event.timestamp)
        applyPendingReply(from: event)
    }

    private mutating func mergeNonAdvancingEvent(_ event: AgentEvent) {
        // Non-advancing events may still carry relationship context discovered
        // during reconciliation. Merge it without changing state or recency.
        mergeRelationshipContext(from: event)
        let eventProjectName = resolvedProjectName(for: event.workingDirectory)
        if let directory = event.workingDirectory?.nonEmpty {
            if workingDirectory == nil {
                workingDirectory = directory
                projectName = eventProjectName
            }
        }
        applicationURL = applicationURL ?? event.applicationURL
        // Plan/workflow only at equal-or-newer timestamps so a reordered stale
        // snapshot cannot rewrite execution UI under a newer state.
        if event.timestamp >= updatedAt {
            mergePlan(from: event)
            applyWorkflowUpdate(event.workflowUpdate, at: event.timestamp)
        }
        applyTask(from: event, projectName: eventProjectName)
        if event.resolvedState == .waitingForUser, let pending = event.pendingReply {
            mergePendingReply(pending)
        }
    }

    private mutating func applyPendingReply(from event: AgentEvent) {
        if event.resolvedState == .waitingForUser {
            if let pending = event.pendingReply {
                mergePendingReply(pending)
            }
        } else if event.resolvedState.isTerminal {
            pendingReplies.removeAll()
            pendingReply = nil
        }
    }

    private mutating func mergePendingReply(_ pending: AgentPendingReply) {
        pendingReplies.removeAll { $0.replyId == pending.replyId }
        pendingReplies.append(pending)
        pendingReply = pending
    }

    public mutating func retainPendingReplies(where isLive: (UUID) -> Bool) {
        pendingReplies.removeAll { !isLive($0.replyId) }
        pendingReply = pendingReplies.last
    }

    /// Drops a reply the user has already answered.
    @discardableResult
    public mutating func removePendingReply(_ replyId: UUID) -> Bool {
        guard pendingReplies.contains(where: { $0.replyId == replyId }) else { return false }
        pendingReplies.removeAll { $0.replyId == replyId }
        pendingReply = pendingReplies.last
        return true
    }

    private mutating func applyTask(from event: AgentEvent, projectName: String?) {
        task = Self.resolvedTask(
            current: task,
            event: event,
            projectName: projectName
        )
    }

    private static func resolvedTask(
        current: String,
        event: AgentEvent,
        projectName: String?
    ) -> String {
        if event.hasOfficialSessionTitle,
           let official = event.task.flatMap(AgentTaskTitle.displayable)
        {
            return official
        }
        return AgentTaskTitle.assigned(
            current: current,
            incoming: event.task,
            projectName: projectName
        )
    }

    private static func projectName(from directory: String?) -> String? {
        directory.flatMap(ProjectIdentity.name(fromWorkingDirectory:))
    }

    /// Reuse the stored name while an event remains in the same working copy.
    /// Worktree metadata is often deleted before its completed session expires.
    private func resolvedProjectName(for eventDirectory: String?) -> String? {
        guard let directory = eventDirectory?.nonEmpty ?? workingDirectory else {
            return projectName
        }
        if directory == workingDirectory, let projectName {
            return projectName
        }
        return Self.projectName(from: directory)
    }

    private mutating func mergeRelationshipContext(from event: AgentEvent) {
        if let eventOrigin = event.origin, !eventOrigin.isEmpty {
            origin = eventOrigin
        }
        parentSessionId = event.parentSessionId ?? parentSessionId
        agentRole = event.agentRole ?? agentRole
    }

    private mutating func mergePlan(from event: AgentEvent) {
        guard let eventPlan = event.plan else { return }
        guard let currentPlan = plan else {
            plan = eventPlan
            return
        }
        if eventPlan.updatedAt >= currentPlan.updatedAt {
            plan = eventPlan
        }
    }

    private func shouldIgnoreGrokTurnSettlement(_ event: AgentEvent) -> Bool {
        guard provider == .grok, event.provider == .grok else { return false }

        // idle_prompt is an outcome-agnostic backstop. Once a real terminal
        // report has already settled this turn, never let the delayed ping
        // replace a success/failure outcome with a synthetic completion.
        if event.isGrokIdlePrompt {
            return state.isTerminal
        }

        guard event.isGrokTurnEnd,
              let promptId = event.metadata?["promptId"]?.nonEmpty
        else { return false }

        let startedPromptIds = recentEvents.compactMap { recentEvent -> String? in
            guard recentEvent.isUserPromptSubmit else { return nil }
            return recentEvent.metadata?["promptId"]?.nonEmpty
        }
        guard let latestPromptId = startedPromptIds.first else {
            // Grok can report an interrupted bash-mode turn without a matching
            // UserPromptSubmit. An unseen prompt id must still settle.
            return false
        }

        // Only a prompt id we positively recognize as an older turn is stale.
        // Unknown ids still settle, matching Grok's documented host contract.
        return promptId != latestPromptId && startedPromptIds.contains(promptId)
    }

    /// Reordered completion still wins within a turn, but never across a newer prompt.
    private func isTerminalBeforeCurrentTurn(_ event: AgentEvent) -> Bool {
        guard event.resolvedState.isTerminal,
              let latestTurnStartedAt
        else { return false }
        return event.timestamp < latestTurnStartedAt
    }

    private mutating func recordRecentEvent(_ event: AgentEvent) {
        recentEvents.append(event)
        recentEvents.sort { $0.timestamp > $1.timestamp }
        recentEvents = Array(recentEvents.prefix(Self.recentEventLimit))
    }

    public mutating func complete(as terminalState: AgentState, at timestamp: Date) {
        guard terminalState.isTerminal, isActive else { return }
        state = terminalState
        completedAt = timestamp
        updatedAt = max(updatedAt, timestamp)
        currentActivity = terminalState == .failed ? "Session failed" : "Session ended"
        pendingReply = nil
        reconcilePlanWithTerminalState(at: timestamp)
    }

    /// Marks an active session as cold-start-unverified without inventing a
    /// completion. Recency and last activity text are preserved so a mid-task
    /// restart does not look like the work finished.
    public mutating func markUnknown() {
        guard isActive, state != .waitingForUser, state != .unknown else { return }
        state = .unknown
        completedAt = nil
    }

    /// Applies lifecycle evidence discovered outside the live hook stream
    /// (for example Grok on-disk workflow status) without treating restore as
    /// a new agent turn.
    @discardableResult
    public mutating func applyRestoredLifecycle(
        state restoredState: AgentState,
        activity restoredActivity: String?,
        at timestamp: Date
    ) -> Bool {
        guard state == .unknown else { return false }
        if restoredState.isTerminal {
            complete(as: restoredState, at: timestamp)
            return true
        }
        guard restoredState.isActive, restoredState != .unknown else { return false }
        state = restoredState
        if let restoredActivity = restoredActivity?.nonEmpty {
            currentActivity = restoredActivity
        }
        completedAt = nil
        return true
    }

    /// Merges a workflow snapshot discovered from Grok's on-disk session data.
    /// Restoration is not live agent activity, so it must not advance session
    /// recency or add a duplicate event on every app launch.
    @discardableResult
    public mutating func reconcileRestoredWorkflow(_ event: AgentEvent) -> Bool {
        guard provider == .grok, let update = event.workflowUpdate else { return false }
        var changed = repairLegacyRestoredWorkflowRecency(
            workflowID: update.id,
            authoritativeTimestamp: event.timestamp
        )

        if AgentTaskTitle.displayable(task) == nil, let restoredTask = event.task.flatMap(AgentTaskTitle.displayable) {
            task = restoredTask
            changed = true
        }

        if upsertWorkflow(update, at: event.timestamp) {
            changed = true
        }
        return changed
    }

    private mutating func repairLegacyRestoredWorkflowRecency(
        workflowID: String,
        authoritativeTimestamp: Date
    ) -> Bool {
        // Older builds stamped startup reconciliation with Date(). Only repair
        // when the session's current recency is itself one of those later
        // synthetic workflow events. The tolerance preserves legitimate hook
        // delivery a few moments after state.json was written.
        let cutoff = authoritativeTimestamp.addingTimeInterval(5)
        let latestWasSyntheticRestore = recentEvents.contains { event in
            event.timestamp == updatedAt
                && event.timestamp > cutoff
                && event.isGrokWorkflowState
        }
        guard latestWasSyntheticRestore else { return false }

        recentEvents.removeAll { event in
            event.timestamp > cutoff && event.isGrokWorkflowState
        }

        let latestRemainingEvent = recentEvents.map(\.timestamp).max() ?? .distantPast
        let repairedUpdatedAt = max(max(startedAt, authoritativeTimestamp), latestRemainingEvent)
        updatedAt = repairedUpdatedAt

        if state.isTerminal {
            let latestTerminalEvent = recentEvents
                .filter { $0.resolvedState.isTerminal }
                .map(\.timestamp)
                .max() ?? .distantPast
            completedAt = max(max(startedAt, authoritativeTimestamp), latestTerminalEvent)
        }

        if let index = workflows.firstIndex(where: { $0.id == workflowID }),
           workflows[index].updatedAt > cutoff
        {
            workflows[index].updatedAt = authoritativeTimestamp
        }
        return true
    }

    private mutating func applyWorkflowUpdate(_ update: AgentWorkflowUpdate?, at timestamp: Date) {
        guard let update else { return }
        upsertWorkflow(update, at: timestamp, ignoringOlder: true)
    }

    /// Merges `update` into its workflow in place (or starts one), then keeps
    /// the newest `historyLimit` runs. `ignoringOlder` drops an update older
    /// than the stored run. Returns whether the workflow changed.
    @discardableResult
    private mutating func upsertWorkflow(
        _ update: AgentWorkflowUpdate,
        at timestamp: Date,
        ignoringOlder: Bool = false
    ) -> Bool {
        let index = workflows.firstIndex { $0.id == update.id }
        let existing = index.map { workflows[$0] }
        if ignoringOlder, let existing, timestamp < existing.updatedAt {
            return false
        }
        let merged = AgentWorkflow(
            id: update.id,
            title: update.title?.nonEmpty ?? existing?.title ?? "Workflow",
            status: update.status ?? existing?.status ?? .running,
            steps: update.steps ?? existing?.steps ?? [],
            updatedAt: timestamp
        )
        if let index {
            workflows[index] = merged
        } else {
            workflows.append(merged)
        }
        // Always re-sort: a legacy recency repair may have moved timestamps.
        workflows.sort { $0.updatedAt > $1.updatedAt }
        workflows = Array(workflows.prefix(Self.historyLimit))
        return merged != existing
    }

    private mutating func reconcilePlanWithTerminalState(at timestamp: Date) {
        guard state == .completed else { return }
        plan?.completeUnfinishedSteps(at: timestamp)
    }

    private enum CodingKeys: String, CodingKey {
        case id, provider, task, currentActivity, state, startedAt, updatedAt, completedAt
        case workingDirectory, projectName, recentFiles, recentEvents, applicationURL, origin
        case parentSessionId, agentRole, plan, workflows, pendingReply, pendingReplies
        case hasOfficialSessionTitle, isInternalHelper
        case latestTurnStartedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        provider = try values.decode(AgentProvider.self, forKey: .provider)
        let decodedTask = try values.decode(String.self, forKey: .task)
        task = AgentTaskTitle.isHousekeeping(decodedTask)
            ? decodedTask
            : (AgentTaskTitle.displayable(decodedTask) ?? AgentTaskTitle.untitled)
        currentActivity = try values.decode(String.self, forKey: .currentActivity)
        state = try values.decode(AgentState.self, forKey: .state)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory)
        projectName = try values.decodeIfPresent(String.self, forKey: .projectName)?.nonEmpty
            ?? Self.projectName(from: workingDirectory)
        recentFiles = Array(try values.decode([String].self, forKey: .recentFiles).prefix(Self.historyLimit))
        recentEvents = Array(
            try values.decode([AgentEvent].self, forKey: .recentEvents)
                .sorted { $0.timestamp > $1.timestamp }
                .prefix(Self.recentEventLimit)
        )
        latestTurnStartedAt = try values.decodeIfPresent(Date.self, forKey: .latestTurnStartedAt)
            ?? recentEvents.filter(\.isUserPromptSubmit).map(\.timestamp).max()
        applicationURL = try values.decodeIfPresent(URL.self, forKey: .applicationURL)
        origin = try values.decodeIfPresent(AgentOrigin.self, forKey: .origin)
        parentSessionId = try values.decodeIfPresent(String.self, forKey: .parentSessionId)
        agentRole = try values.decodeIfPresent(String.self, forKey: .agentRole)
        plan = try values.decodeIfPresent(AgentPlan.self, forKey: .plan)
        workflows = Array(
            (try values.decodeIfPresent([AgentWorkflow].self, forKey: .workflows) ?? [])
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(Self.historyLimit)
        )
        pendingReply = try values.decodeIfPresent(AgentPendingReply.self, forKey: .pendingReply)
        pendingReplies = try values.decodeIfPresent([AgentPendingReply].self, forKey: .pendingReplies)
            ?? pendingReply.map { [$0] }
            ?? []
        if state != .waitingForUser {
            pendingReply = nil
            pendingReplies.removeAll()
        }
        hasOfficialSessionTitle = try values.decodeIfPresent(Bool.self, forKey: .hasOfficialSessionTitle)
            ?? recentEvents.contains { $0.hasOfficialSessionTitle }
        if let persistedHelper = try values.decodeIfPresent(Bool.self, forKey: .isInternalHelper) {
            isInternalHelper = persistedHelper
        } else {
            let helperProvider = provider
            let helperTask = task
            let matchedRecentEvent = recentEvents.contains { event in
                event.task.map { AgentTaskTitle.isInternalHelper($0, provider: helperProvider) } == true
            }
            isInternalHelper = AgentTaskTitle.isInternalHelper(helperTask, provider: helperProvider)
                || matchedRecentEvent
        }
        reconcilePlanWithTerminalState(at: completedAt ?? updatedAt)
    }
}

private extension AgentEvent {
    var isGrokWorkflowState: Bool {
        metadata?["hookEvent"] == "grokWorkflowState"
    }

    var hasOfficialSessionTitle: Bool {
        metadata?["titleSource"] == "session"
    }

    var explicitlyResumesSession: Bool {
        if type == .started { return true }
        guard let hookEvent = metadata?["hookEvent"] else { return false }
        return HookEventName(rawEventName: hookEvent)?.resumesSession == true
    }

    var isUserPromptSubmit: Bool {
        guard let hookEvent = metadata?["hookEvent"] else { return false }
        return HookEventName(rawEventName: hookEvent) == .userPromptSubmit
    }

    var isGrokTurnEnd: Bool {
        guard provider == .grok,
              let hookEvent = metadata?["hookEvent"],
              let eventName = HookEventName(rawEventName: hookEvent)
        else { return false }
        switch eventName {
        case .stop, .stopFailure, .stopCancelled:
            return true
        default:
            return false
        }
    }

    var isGrokIdlePrompt: Bool {
        guard provider == .grok,
              let hookEvent = metadata?["hookEvent"],
              HookEventName(rawEventName: hookEvent) == .notification,
              let notificationType = metadata?["notificationType"]
        else { return false }
        return notificationType
            .replacingOccurrences(of: "-", with: "_")
            .lowercased() == "idle_prompt"
    }
}
