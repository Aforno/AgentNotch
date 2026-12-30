import AgentsNotchCore
import Darwin
import Foundation
import Observation

enum SessionDestination: Equatable { case notch(String), activityCenter(String) }

/// Windows and panels the runtime can ask the app delegate to show.
enum Route { case activityCenter(search: Bool), settings, onboarding }

/// Wires the hook server, session store, history, integrations, and
/// notifications together. Views read state from here and call its actions.
@Observable
@MainActor
final class AppRuntime {
    let store = SessionStore()
    let integrations: Integrations
    let notifications = Notifications()
    let updates = UpdateService()

    private(set) var serverError: String?
    private(set) var historyNotice: String?
    /// A session another surface asked the notch or Activity Center to show.
    private(set) var requestedSession: SessionDestination?
    private(set) var searchRequest = 0
    private(set) var notchToggleRequest = 0
    var settingsPane = SettingsPane.general
    /// True when the notch surface is off or unavailable; the menu bar item then appears.
    var surfaceHidden = false
    @ObservationIgnored var route: (Route) -> Void = { _ in }
    @ObservationIgnored weak var panel: NotchPanelController?
    @ObservationIgnored var shortcuts: GlobalShortcut?
    private(set) var shortcutErrors: [GlobalShortcut.Slot: String] = [:]

    @ObservationIgnored private let socketURL: URL
    @ObservationIgnored private let history: SessionHistory
    @ObservationIgnored private let answering: @Sendable () -> Bool
    @ObservationIgnored private let saveDebounce: Duration
    @ObservationIgnored private let reconnectGraceDuration: TimeInterval
    @ObservationIgnored private let pruneInterval: Duration
    @ObservationIgnored private var server: HookServer?
    /// The payload behind each held hook, needed to format its answer.
    @ObservationIgnored private var waiters: [UUID: (provider: AgentProvider, payload: HookPayload)] = [:]
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var historyLoadTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var pruneTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var exitSources: [Int32: DispatchSourceProcess] = [:]
    @ObservationIgnored private let historyQueue = DispatchQueue(label: "agentnotch.history", qos: .utility)
    @ObservationIgnored private var canSaveHistory = false
    @ObservationIgnored private var saveInFlight = false
    @ObservationIgnored private var savePendingAfterFlight = false
    @ObservationIgnored private var immediateFlushPending = false
    @ObservationIgnored private var isRunning = false

    /// Restored sessions stay `.unknown` this long before they are assumed finished.
    static let reconnectGrace: TimeInterval = 90
    static let defaultSaveDebounce: Duration = .milliseconds(2500)
    static let defaultPruneInterval: Duration = .seconds(3600)

    init(socketURL: URL = HookSocket.defaultURL, history: SessionHistory = SessionHistory(),
         installer: HookInstaller = HookInstaller(), answering: @escaping @Sendable () -> Bool = { AppRuntime.answersFromNotch },
         saveDebounce: Duration = AppRuntime.defaultSaveDebounce, reconnectGrace: TimeInterval = AppRuntime.reconnectGrace,
         pruneInterval: Duration = AppRuntime.defaultPruneInterval) {
        self.socketURL = socketURL
        self.history = history
        self.answering = answering
        self.saveDebounce = saveDebounce
        self.reconnectGraceDuration = reconnectGrace
        self.pruneInterval = pruneInterval
        integrations = Integrations(installer: installer)
        notifications.onOpenSession = { [weak self] in self?.present($0) }
        notifications.onAnswer = { [weak self] id, replyID, decision in
            guard let self, let session = store.session(id), session.permissionReplyID == replyID else { return }
            answer(session, decision)
        }
        updates.presentStatus = { [weak self] in self?.openSettings(.general) }
    }

    nonisolated static var answersFromNotch: Bool {
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: AppPreferences.Key.answerFromNotchEnabled)
            && !defaults.bool(forKey: AppPreferences.Key.privacyModeEnabled)
    }

    func start() {
        isRunning = true
        store.onChange = { [weak self] in self?.handleStoreChange() }
        // Bind the hook socket immediately; history loads off MainActor in parallel.
        let listenTask = Task { await self.listen() }
        let loadTask = Task { await self.loadHistory() }
        historyLoadTask = loadTask
        tasks = [listenTask, Task { await self.integrations.refreshAll(answering: self.answering()) }, loadTask]
        updates.start()
    }

    /// Awaits completion of the asynchronous startup history load (useful in tests).
    func waitForHistoryLoad() async { await historyLoadTask?.value }

    func stop() {
        isRunning = false
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        historyLoadTask = nil
        for task in [reconnectTask, pruneTask, saveTask] { task?.cancel() }
        (reconnectTask, pruneTask, saveTask) = (nil, nil, nil)
        exitSources.values.forEach { $0.cancel() }
        exitSources.removeAll()
        server?.stop()
        server = nil
        guard canSaveHistory else { return }
        (canSaveHistory, savePendingAfterFlight, immediateFlushPending) = (false, false, false)
        let delta = store.consumePersistenceDelta()
        historyQueue.sync {
            guard !delta.isEmpty else { return }
            try? history.apply(upserts: delta.upserts, deletions: delta.deletions)
        }
    }

    // MARK: Hooks

    /// Starts the listener without changing installed hooks or loading history.
    func startServer() throws {
        let server = HookServer(url: socketURL, handler: { [weak self, answering] request in
            Self.respond(to: request, answering: answering(),
                         publish: { intake in Task { @MainActor in self?.receive(intake) } },
                         report: { hook in Task { @MainActor in self?.integrations.noteUnrecognized(hook) } })
        }, onHangUp: { [weak self] id in Task { @MainActor in self?.hangUp(id) } })
        try server.start()
        self.server = server
        serverError = nil
    }

    /// Binds the socket, retrying with backoff while another process holds it.
    private func listen() async {
        for attempt in 0... {
            if Task.isCancelled { return }
            do { try startServer(); return } catch {
                serverError = error.localizedDescription
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
                if Task.isCancelled { return }
            }
        }
    }

    /// Runs on the server's queue: passive hooks capture parent-PID origin and reply
    /// before mapping; holdable prompts map synchronously so the server can hold.
    nonisolated static func respond(
        to request: HookRequest, answering: Bool, publish: @escaping @Sendable (HookIntake) -> Void,
        report: @escaping @Sendable (UnrecognizedHook) -> Void
    ) -> (response: HookServer.Response, publish: @Sendable () -> Void) {
        if request.event == HookRequest.probeEvent { return (.reply(HookRequest.probeResponse), {}) }
        let passive = HookRequest.passiveResponse(provider: request.provider, event: request.event)
        if !answering || !request.answer || !HookMapper.mayHold(request) {
            let origin = HookMapper.captureOrigin(for: request)
            return (.reply(passive), {
                let (mapped, unrecognized) = HookMapper.read(request, precomputedOrigin: origin)
                if let unrecognized { report(unrecognized) }
                guard var intake = mapped else { return }
                if intake.prompt != nil {
                    intake.prompt = nil
                    if !intake.events.isEmpty { intake.events[0].pendingReply = nil }
                }
                publish(intake)
            })
        }
        let (mapped, unrecognized) = HookMapper.read(request)
        if let unrecognized { report(unrecognized) }
        guard let intake = mapped else { return (.reply(passive), {}) }
        let response: HookServer.Response = intake.prompt.map { .hold($0.id) } ?? .reply(passive)
        return (response, { publish(intake) })
    }

    private func receive(_ intake: HookIntake) {
        var intake = intake
        if let prompt = intake.prompt {
            if answering() {
                waiters[prompt.id] = (intake.provider, intake.payload)
            } else {
                server?.answer(prompt.id, with: HookRequest.passiveResponse(provider: intake.provider.rawValue, event: intake.payload.hookEventName))
                intake.events[0].pendingReply = nil
            }
        }
        integrations.noteEvent(from: intake.provider, hook: intake.payload.hook)
        intake.events.forEach(process)
    }

    private func process(_ event: AgentEvent) {
        let previous = store.session(event.sessionId)
        let waiting = event.state.isTerminal ? store.attentionSessions : []
        guard store.ingest(event), let session = store.session(event.sessionId) else { return }
        let attention = store.attentionSessions
        // Ending a parent can also settle waiting children, without a separate hook for each child.
        for child in waiting where child.id != session.id && store.session(child.id)?.state.isTerminal == true {
            notifications.clear(child.id)
        }
        if !waiters.isEmpty {
            let live = Set(attention.flatMap { $0.pendingReplies.map(\.id) })
            for id in waiters.keys where !live.contains(id) { release(id) }
        }
        notifications.sessionChanged(session, from: previous, waitingCount: attention.count, canAnswer: canAnswer(session))
    }

    /// Return control to the provider as soon as its request can no longer be answered here.
    private func release(_ id: UUID) {
        guard let waiter = waiters[id] else { return }
        server?.answer(id, with: HookRequest.passiveResponse(provider: waiter.provider.rawValue, event: waiter.payload.hookEventName))
        hangUp(id)
    }

    private func hangUp(_ id: UUID) {
        waiters[id] = nil
        let previous = store.sessions.first { $0.pendingReply?.id == id }
        store.removePendingReply(id)
        guard let previous, let session = store.session(previous.id) else { return }
        if canAnswer(session) {
            notifications.sessionChanged(session, from: previous, waitingCount: store.attentionSessions.count, canAnswer: true)
        } else { notifications.clear(session.id) }
    }

    func canAnswer(_ session: AgentSession) -> Bool {
        session.state == .waitingForUser && session.pendingReply.map { waiters[$0.id] != nil } == true && answering()
    }

    func answer(_ session: AgentSession, _ decision: ReplyDecision) {
        guard canAnswer(session), let reply = session.pendingReply, let waiter = waiters[reply.id],
              store.session(session.id)?.pendingReply?.id == reply.id else { return }
        let delivered = server?.answer(reply.id, with: HookMapper.output(for: decision, provider: waiter.provider, payload: waiter.payload))
        hangUp(reply.id)
        guard delivered == true else { return }
        // The reducer keeps the session waiting if another connection still needs a decision.
        process(AgentEvent(sessionId: session.id, provider: session.provider, state: .running, activity: decision.summary))
    }

    /// Re-installs hooks after the answer-mode or privacy preference changes.
    func answerModeChanged() {
        if !answering() { for id in waiters.keys { release(id) } }
        Task { await integrations.refreshAll(answering: answering()) }
    }

    // MARK: Persistence & Event-Driven Maintenance

    private func loadHistory() async {
        let history = self.history
        do {
            let saved = try await Task.detached(priority: .userInitiated) { try history.load() }.value
            guard !Task.isCancelled, isRunning else { return }
            historyNotice = saved.notice
            store.mergeRestored(saved.sessions)
            canSaveHistory = true
            if store.hasPendingPersistenceDelta { scheduleSave(immediate: store.consumeImmediateFlush()) }
            await restoreGrokWorkflows()
            guard !Task.isCancelled, isRunning else { return }
            syncExitWatchers()
            armReconnectGrace()
            pruneHistory()
        } catch {
            guard !Task.isCancelled, isRunning else { return }
            historyNotice = "Session history could not be loaded. Saving is paused. \(error.localizedDescription)"
        }
    }

    private func handleStoreChange() {
        syncExitWatchers()
        if !store.hasUnknownSessions, let reconnectTask { reconnectTask.cancel(); self.reconnectTask = nil }
        let immediate = store.consumeImmediateFlush()
        if canSaveHistory { scheduleSave(immediate: immediate) }
    }

    private func armReconnectGrace() {
        reconnectTask?.cancel(); reconnectTask = nil
        guard store.hasUnknownSessions else { return }
        let delay = reconnectGraceDuration
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.reconnectTask = nil; self?.store.completeUnknown()
        }
    }

    private func syncExitWatchers() {
        let wanted = store.exitWatchedPIDs
        for (pid, source) in exitSources where !wanted.contains(pid) { source.cancel(); exitSources.removeValue(forKey: pid) }
        for pid in wanted where exitSources[pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.exitSources.removeValue(forKey: pid)?.cancel()
                    self?.store.completeExitedSessions(exitedPID: pid)
                }
            }
            exitSources[pid] = source
            source.resume()
            if kill(pid, 0) != 0, errno == ESRCH {
                exitSources.removeValue(forKey: pid)?.cancel()
                Task { @MainActor [weak self] in self?.store.completeExitedSessions(exitedPID: pid) }
            }
        }
    }

    func pruneHistory() {
        let days = UserDefaults.standard.integer(forKey: AppPreferences.Key.historyRetentionDays)
        guard let window = SessionHistory.retention(days: days) else { pruneTask?.cancel(); pruneTask = nil; return }
        store.prune(completedBefore: Date().addingTimeInterval(-window))
        guard isRunning, pruneTask == nil else { return }
        let interval = pruneInterval
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let days = UserDefaults.standard.integer(forKey: AppPreferences.Key.historyRetentionDays)
                guard let window = SessionHistory.retention(days: days) else { return self.pruneTask = nil }
                self.store.prune(completedBefore: Date().addingTimeInterval(-window))
            }
        }
    }

    private func scheduleSave(immediate: Bool = false) {
        guard canSaveHistory else { return }
        if immediate { immediateFlushPending = true }
        if saveInFlight { return savePendingAfterFlight = true }
        saveTask?.cancel()
        if immediateFlushPending { saveTask = nil; return flushPendingSave() }
        let delay = saveDebounce
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil; self.flushPendingSave()
        }
    }

    private func flushPendingSave() {
        guard canSaveHistory, !saveInFlight else { return }
        immediateFlushPending = false
        let delta = store.consumePersistenceDelta()
        guard !delta.isEmpty else { return }
        saveInFlight = true
        historyQueue.async { [weak self, history] in
            var failure: String?
            do { try history.apply(upserts: delta.upserts, deletions: delta.deletions) }
            catch { failure = "Could not save session history: \(error.localizedDescription)" }
            let message = failure
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let message { self.historyNotice = message }
                self.saveInFlight = false
                if self.savePendingAfterFlight {
                    self.savePendingAfterFlight = false; self.scheduleSave(immediate: self.immediateFlushPending)
                }
            }
        }
    }

    /// Only persisted, unverified sessions may take lifecycle evidence from Grok's files.
    private func restoreGrokWorkflows() async {
        let candidates = store.sessions.filter { $0.provider == .grok && $0.state == .unknown }
        guard !candidates.isEmpty else { return }
        let home = integrations.installer.home
        let evidence = await Task.detached(priority: .utility) {
            candidates.compactMap { ProviderContext.restoredWorkflow(for: $0, home: home) }
        }.value
        guard !Task.isCancelled, !evidence.isEmpty else { return }
        store.update { sessions in
            for event in evidence {
                guard let index = sessions.firstIndex(where: { $0.id == event.sessionId && $0.state == .unknown }) else { continue }
                sessions[index].restoreWorkflow(event)
            }
        }
    }

    // MARK: Navigation

    @discardableResult
    func setShortcut(_ choice: GlobalShortcutChoice, for slot: GlobalShortcut.Slot) -> Bool {
        let registered = shortcuts?.register(choice, for: slot) == true
        shortcutErrors[slot] = registered ? nil : "\(choice.title) is unavailable. Choose a different shortcut."
        return registered
    }

    func present(_ sessionID: String) {
        guard store.session(sessionID) != nil else { return }
        if panel?.isSurfaceEnabled == true, store.group(containing: sessionID)?.isActive == true {
            requestedSession = .notch(sessionID); panel?.show()
        } else {
            requestedSession = .activityCenter(sessionID); route(.activityCenter(search: false))
        }
    }

    func consumeRequestedSession() { requestedSession = nil }
    func openActivityCenter(search: Bool = false) { if search { searchRequest += 1 }; route(.activityCenter(search: search)) }
    func toggleNotch() {
        guard panel?.isSurfaceEnabled == true else { return openActivityCenter() }
        panel?.show(); notchToggleRequest += 1
    }
    func openSettings(_ pane: SettingsPane? = nil) { if let pane { settingsPane = pane }; route(.settings) }
}
