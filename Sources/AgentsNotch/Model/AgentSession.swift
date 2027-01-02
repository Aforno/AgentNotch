import Foundation

/// One agent conversation (or subagent) folded from its events.
struct AgentSession: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var provider: AgentProvider
    var task = TaskTitle.untitled {
        didSet { if task != oldValue { refreshDisplayTitle() } }
    }
    var activity: String
    var state: AgentState
    var startedAt: Date
    var updatedAt: Date
    var completedAt: Date?
    var cwd: String?
    var projectName: String? {
        didSet { if projectName != oldValue { refreshDisplayTitle() } }
    }
    var recentFiles: [String] = []
    /// Newest first, capped at `eventLimit`; slimmed to timeline fields for compact persistence.
    var events: [AgentEvent] = []
    var applicationURL: URL?
    var origin: AgentOrigin?
    var parentSessionId: String?
    var agentRole: String?
    var plan: AgentPlan?
    var workflows: [AgentWorkflow] = []
    var pendingReplies: [PendingReply] = []
    var officialTitle = false
    var isInternalHelper = false
    /// Keep the current turn identifiable even after its submit leaves the timeline.
    var turnStartedAt: Date?
    private var turnPromptId: String?
    private(set) var endedByClaudeInterrupt = false
    var waitingSince: Date?
    var waitingDuration: TimeInterval = 0

    /// Cached display title, updated only when `task` or `projectName` changes.
    private(set) var displayTitle: String = TaskTitle.untitled

    static let eventLimit = 50
    static let historyLimit = 6

    private enum CodingKeys: String, CodingKey {
        case id, provider, task, activity, state, startedAt, updatedAt, completedAt
        case cwd, projectName, recentFiles, events, applicationURL, origin
        case parentSessionId, agentRole, plan, workflows, pendingReplies
        case officialTitle, isInternalHelper, turnStartedAt, turnPromptId, endedByClaudeInterrupt, waitingSince, waitingDuration
    }

    init(event: AgentEvent) {
        id = event.sessionId
        provider = event.provider
        activity = event.activity
        state = event.state
        startedAt = event.timestamp
        updatedAt = event.timestamp
        turnStartedAt = event.hook == .userPromptSubmit ? event.timestamp : nil
        turnPromptId = event.hook == .userPromptSubmit ? event.promptId : nil
        waitingSince = event.state == .waitingForUser ? event.timestamp : nil
        mergeContext(event)
        advance(with: event)
        record(event)
        refreshDisplayTitle()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        provider = try container.decode(AgentProvider.self, forKey: .provider)
        task = try container.decodeIfPresent(String.self, forKey: .task) ?? TaskTitle.untitled
        activity = try container.decode(String.self, forKey: .activity)
        state = try container.decode(AgentState.self, forKey: .state)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        projectName = try container.decodeIfPresent(String.self, forKey: .projectName)
        let files = try container.decodeIfPresent([String].self, forKey: .recentFiles) ?? []
        let directory = cwd
        var seen = Set<String>()
        recentFiles = files.map { Self.filePath($0, in: directory) }.filter { seen.insert($0).inserted }
        events = (try container.decodeIfPresent([AgentEvent].self, forKey: .events) ?? []).map(Self.slimmed)
        applicationURL = try container.decodeIfPresent(URL.self, forKey: .applicationURL)
        origin = try container.decodeIfPresent(AgentOrigin.self, forKey: .origin)
        parentSessionId = try container.decodeIfPresent(String.self, forKey: .parentSessionId)
        agentRole = try container.decodeIfPresent(String.self, forKey: .agentRole)
        plan = try container.decodeIfPresent(AgentPlan.self, forKey: .plan)
        workflows = try container.decodeIfPresent([AgentWorkflow].self, forKey: .workflows) ?? []
        pendingReplies = try container.decodeIfPresent([PendingReply].self, forKey: .pendingReplies) ?? []
        officialTitle = try container.decodeIfPresent(Bool.self, forKey: .officialTitle) ?? false
        isInternalHelper = try container.decodeIfPresent(Bool.self, forKey: .isInternalHelper) ?? false
        turnStartedAt = try container.decodeIfPresent(Date.self, forKey: .turnStartedAt)
        turnPromptId = try container.decodeIfPresent(String.self, forKey: .turnPromptId)
        endedByClaudeInterrupt = try container.decodeIfPresent(Bool.self, forKey: .endedByClaudeInterrupt) ?? false
        waitingSince = try container.decodeIfPresent(Date.self, forKey: .waitingSince)
        waitingDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .waitingDuration) ?? 0
        refreshDisplayTitle()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(provider, forKey: .provider)
        try container.encode(task, forKey: .task)
        try container.encode(activity, forKey: .activity)
        try container.encode(state, forKey: .state)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encodeIfPresent(cwd, forKey: .cwd)
        try container.encodeIfPresent(projectName, forKey: .projectName)
        try container.encode(recentFiles, forKey: .recentFiles)
        try container.encode(events.map(Self.slimmed), forKey: .events)
        try container.encodeIfPresent(applicationURL, forKey: .applicationURL)
        try container.encodeIfPresent(origin, forKey: .origin)
        try container.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try container.encodeIfPresent(agentRole, forKey: .agentRole)
        try container.encodeIfPresent(plan, forKey: .plan)
        try container.encode(workflows, forKey: .workflows)
        try container.encode(pendingReplies, forKey: .pendingReplies)
        try container.encode(officialTitle, forKey: .officialTitle)
        try container.encode(isInternalHelper, forKey: .isInternalHelper)
        try container.encodeIfPresent(turnStartedAt, forKey: .turnStartedAt)
        try container.encodeIfPresent(turnPromptId, forKey: .turnPromptId)
        if endedByClaudeInterrupt { try container.encode(true, forKey: .endedByClaudeInterrupt) }
        try container.encodeIfPresent(waitingSince, forKey: .waitingSince)
        try container.encode(waitingDuration, forKey: .waitingDuration)
    }

    var isActive: Bool { state.isActive }
    var isSubagent: Bool { parentSessionId != nil }
    var pendingReply: PendingReply? { pendingReplies.last }

    /// Strips fields already folded onto `AgentSession`, leaving only timeline and turn-matching fields.
    static func slimmed(_ event: AgentEvent) -> AgentEvent {
        AgentEvent(
            id: event.id,
            sessionId: event.sessionId,
            provider: event.provider,
            hook: event.hook,
            state: event.state,
            activity: event.activity,
            timestamp: event.timestamp,
            tool: event.tool,
            toolCallID: event.toolCallID,
            promptId: event.promptId,
            pendingReply: event.pendingReply.map { PendingReply(id: $0.id, title: "", kind: .elicitation, createdAt: $0.createdAt) }
        )
    }

    func totalDuration(at now: Date = Date()) -> TimeInterval {
        max(0, (completedAt ?? now).timeIntervalSince(startedAt))
    }

    func totalWaitingDuration(at now: Date = Date()) -> TimeInterval {
        let open = state == .waitingForUser ? waitingSince.map { max(0, now.timeIntervalSince($0)) } ?? 0 : 0
        return waitingDuration + open
    }

    /// Folds `event` in. Returns whether it advanced the session's state.
    /// Each hold in `advances(to:)` is a separately discovered ordering bug.
    @discardableResult
    mutating func apply(_ event: AgentEvent) -> Bool {
        defer { record(event) }
        if provider == .claudeCode, ignoresClaudeCallback(event) { return false }
        startedAt = min(startedAt, event.timestamp)
        // OpenCode also emits a prompt-less submit for busy signals and individual permission replies.
        if event.hook == .userPromptSubmit, event.timestamp > (turnStartedAt ?? .distantPast),
           provider != .openCode || event.task != nil || state.isTerminal {
            turnStartedAt = event.timestamp
            turnPromptId = event.promptId
            retireEarlierRequests(before: event)
        }
        guard advances(to: event) else {
            mergeContext(event)
            if cwd == nil { setDirectory(event.cwd) }
            if event.timestamp >= updatedAt { mergeExecution(event) }
            return false
        }
        mergeContext(event)
        advance(with: event)
        return true
    }

    /// Claude can start the next prompt while Interrupt is still running. Neither the old
    /// turn's callbacks nor a delayed submit for an interrupted prompt should change the new one.
    private func ignoresClaudeCallback(_ event: AgentEvent) -> Bool {
        if event.hook == .sessionStart { return false }
        if event.hook == .userPromptSubmit {
            guard let promptId = event.promptId else { return false }
            if endedByClaudeInterrupt, promptId == turnPromptId { return true }
            return events.contains { $0.hook == .stopCancelled && $0.promptId == promptId }
        }
        if state.isTerminal, event.hook == .stopCancelled || endedByClaudeInterrupt { return true }
        guard let promptId = event.promptId, let turnPromptId, event.hook != .sessionEnd else { return false }
        return promptId != turnPromptId
    }

    /// Tool activity can overtake a new turn's submit hook while an older permission is held.
    private mutating func retireEarlierRequests(before submit: AgentEvent) {
        guard !pendingReplies.isEmpty else { return }
        let newer = events.prefix { $0.timestamp >= submit.timestamp }
        let current = Set(newer.compactMap { $0.pendingReply?.id })
        pendingReplies.removeAll { !current.contains($0.id) }
        if let reply = pendingReply {
            activity = reply.title
        } else if submit.timestamp < updatedAt {
            // The submit itself won't advance the session. Reveal the activity that superseded it.
            let latest = newer.first { $0.state.isActive && $0.hook != .sessionStart } ?? submit
            finishWaiting(at: submit.timestamp)
            state = latest.state
            activity = latest.activity
            if state == .waitingForUser { waitingSince = latest.timestamp }
        }
    }

    mutating func complete(as terminal: AgentState = .completed, at date: Date) {
        guard isActive else { return }
        finishWaiting(at: date)
        state = terminal
        activity = terminal == .failed ? "Session failed" : "Session ended"
        completedAt = date
        updatedAt = max(updatedAt, date)
        pendingReplies = []
        settlePlan(at: date)
    }

    /// Cold start: keep recency and text, but stop claiming the agent is working.
    mutating func markUnknown() {
        guard isActive else { return }
        finishWaiting(at: updatedAt)
        state = .unknown
    }

    /// Apply workflow evidence without adding a live event or refreshing its last-active time.
    mutating func restoreWorkflow(_ event: AgentEvent) {
        guard state == .unknown, event.timestamp >= (turnStartedAt ?? .distantPast) else { return }
        mergeExecution(event)
        state = event.state
        activity = event.activity
        updatedAt = max(updatedAt, event.timestamp)
        completedAt = state.isTerminal ? updatedAt : nil
        settlePlan(at: updatedAt)
    }

    private func advances(to event: AgentEvent) -> Bool {
        let terminal = event.state.isTerminal
        // Closing an idle client must not replace the turn's outcome or extend its duration.
        if state.isTerminal, event.hook == .sessionEnd, event.state == .completed { return false }
        // A completion or permission from before the latest prompt belongs to an older turn.
        if terminal || event.state == .waitingForUser, let turnStartedAt, event.timestamp < turnStartedAt { return false }
        if ignoresGrokSettlement(event) { return false }
        let starts = event.hook == .sessionStart || event.hook == .subagentStart
        // Delayed SessionStart must never rewind progressed work or clear a wait.
        if starts, !terminal, isActive, state != .starting, state != .unknown { return false }
        let resumes = starts || event.hook == .userPromptSubmit
        // Only an explicit new turn reopens a finished session.
        if state.isTerminal, !terminal, !resumes { return false }
        // A registered reply may arrive after a concurrent tool event.
        if event.state == .waitingForUser, event.pendingReply != nil { return true }
        // A same-instant event must not hide a prompt that is still waiting.
        if event.timestamp == updatedAt, state == .waitingForUser, !terminal, !resumes { return false }
        // Concurrent hooks reorder; a terminal event still wins over activity.
        return event.timestamp >= updatedAt || (isActive && terminal)
    }

    /// Grok repeats turn-end signals: an idle ping after a real outcome, and
    /// Stops for prompts we know are older than the current one.
    private func ignoresGrokSettlement(_ event: AgentEvent) -> Bool {
        guard provider == .grok else { return false }
        if event.hook == .notification, event.state.isTerminal { return state.isTerminal }
        guard event.hook?.isTurnEnd == true, let promptId = event.promptId else { return false }
        let prompts = events.filter { $0.hook == .userPromptSubmit }.compactMap(\.promptId)
        return prompts.first.map { $0 != promptId && prompts.contains(promptId) } ?? false
    }

    private mutating func advance(with event: AgentEvent) {
        if provider == .claudeCode {
            endedByClaudeInterrupt = event.hook == .stopCancelled && event.state == .completed
            if endedByClaudeInterrupt { turnPromptId = event.promptId ?? turnPromptId }
            if event.hook == .sessionStart { turnPromptId = nil }
        }
        // Other tools may finish while a permission hook is still blocked.
        let keepsWait = state == .waitingForUser && !pendingReplies.isEmpty
            && event.state.isActive && event.pendingReply == nil
        if !keepsWait {
            if state == .waitingForUser, event.state != .waitingForUser {
                finishWaiting(at: event.timestamp)
            } else if event.state == .waitingForUser, waitingSince == nil {
                waitingSince = event.timestamp
            }
            state = event.state
            activity = event.activity.nonEmpty ?? activity
        }
        updatedAt = max(updatedAt, event.timestamp)
        completedAt = state.isTerminal ? event.timestamp : nil
        setDirectory(event.cwd)
        if let file = event.file?.nonEmpty {
            let path = Self.filePath(file, in: cwd)
            recentFiles = Array(([path] + recentFiles.filter { $0 != path }).prefix(Self.historyLimit))
        }
        mergeExecution(event)
        if state == .completed { settlePlan(at: event.timestamp) }
        if event.state.isTerminal { pendingReplies = [] }
        if event.state == .waitingForUser, let reply = event.pendingReply { addReply(reply) }
    }

    private mutating func mergeContext(_ event: AgentEvent) {
        applicationURL = event.applicationURL ?? applicationURL
        origin = event.origin ?? origin
        parentSessionId = event.parentSessionId ?? parentSessionId
        agentRole = event.agentRole ?? agentRole
        officialTitle = officialTitle || event.officialTitle
        isInternalHelper = isInternalHelper || TaskTitle.isInternalHelper(event.task, provider: provider)
        if event.officialTitle, let title = TaskTitle.displayable(event.task) {
            task = title
        } else {
            task = TaskTitle.merged(current: task, incoming: event.task, projectName: projectName)
        }
    }

    private mutating func setDirectory(_ directory: String?) {
        guard let directory = directory?.nonEmpty, directory != cwd else { return }
        cwd = directory
        projectName = ProjectIdentity.name(of: directory)
    }

    /// Resolve patch paths while we still know the agent's working directory for that edit.
    private static func filePath(_ file: String, in directory: String?) -> String {
        guard !file.hasPrefix("/"), let directory, directory.hasPrefix("/") else { return file }
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        return URL(fileURLWithPath: file, isDirectory: false, relativeTo: base).standardizedFileURL.path
    }

    private mutating func mergeExecution(_ event: AgentEvent) {
        if let incoming = event.plan, incoming.updatedAt >= plan?.updatedAt ?? .distantPast {
            plan = incoming
        }
        guard let update = event.workflow else { return }
        let existing = workflows.first { $0.id == update.id }
        guard event.timestamp >= existing?.updatedAt ?? .distantPast else { return }
        let merged = AgentWorkflow(
            id: update.id,
            title: update.title?.nonEmpty ?? existing?.title ?? "Workflow",
            status: update.status ?? existing?.status ?? .running,
            steps: update.steps ?? existing?.steps ?? [],
            updatedAt: event.timestamp
        )
        workflows = Array(([merged] + workflows.filter { $0.id != update.id }).prefix(Self.historyLimit))
    }

    private mutating func addReply(_ reply: PendingReply) {
        pendingReplies = pendingReplies.filter { $0.id != reply.id } + [reply]
    }

    private mutating func finishWaiting(at date: Date) {
        guard let since = waitingSince else { return }
        waitingDuration += max(0, date.timeIntervalSince(since))
        waitingSince = nil
    }

    private mutating func settlePlan(at date: Date) {
        guard state == .completed, var settled = plan else { return }
        for index in settled.steps.indices where settled.steps[index].status == .pending
            || settled.steps[index].status == .inProgress {
            settled.steps[index].status = .completed
        }
        guard settled != plan else { return }
        settled.updatedAt = max(settled.updatedAt, date)
        plan = settled
    }

    private mutating func record(_ event: AgentEvent) {
        let slim = Self.slimmed(event)
        let index = events.firstIndex { $0.timestamp <= slim.timestamp } ?? events.endIndex
        events.insert(slim, at: index)
        if events.count > Self.eventLimit { events.removeLast(events.count - Self.eventLimit) }
    }

    private mutating func refreshDisplayTitle() {
        displayTitle = TaskTitle.displayable(task) ?? projectName ?? TaskTitle.untitled
    }
}
