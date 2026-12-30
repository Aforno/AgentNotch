import AgentsNotchCore
import Foundation
import Observation

enum SessionDestination: Equatable {
    case notch(String)
    case activityCenter(String)
}

/// Windows and panels the runtime can ask the app delegate to show.
enum Route {
    case activityCenter(search: Bool)
    case settings
    case onboarding
}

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
    @ObservationIgnored private var server: HookServer?
    /// The payload behind each held hook, needed to format its answer.
    @ObservationIgnored private var waiters: [UUID: (provider: AgentProvider, payload: HookPayload)] = [:]
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    @ObservationIgnored private let historyQueue = DispatchQueue(label: "agentnotch.history", qos: .utility)
    @ObservationIgnored private var canSaveHistory = false

    /// Restored sessions stay `.unknown` this long before they are assumed finished.
    static let reconnectGrace: TimeInterval = 90

    init(socketURL: URL = HookSocket.defaultURL, history: SessionHistory = SessionHistory(),
         installer: HookInstaller = HookInstaller(), answering: @escaping @Sendable () -> Bool = { AppRuntime.answersFromNotch }) {
        self.socketURL = socketURL
        self.history = history
        self.answering = answering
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
        do {
            let saved = try history.load()
            historyNotice = saved.notice
            store.restore(saved.sessions)
            canSaveHistory = true
        } catch {
            historyNotice = "Session history could not be loaded. Saving is paused. \(error.localizedDescription)"
        }
        store.onChange = { [weak self] in self?.scheduleSave() }
        tasks = [
            Task { await self.listen() },
            Task { await self.integrations.refreshAll(answering: self.answering()) },
            Task { await self.maintain() },
        ]
        updates.start()
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        server?.stop()
        server = nil
        saveTask?.cancel()
        guard canSaveHistory else { return }
        canSaveHistory = false
        let sessions = store.sessions
        historyQueue.sync { try? history.save(sessions) }
    }

    // MARK: Hooks

    /// Starts the listener without changing installed hooks or loading history.
    func startServer() throws {
        let server = HookServer(url: socketURL, handler: { [weak self, answering] request in
            Self.respond(to: request, answering: answering(),
                         publish: { intake in Task { @MainActor in self?.receive(intake) } },
                         report: { hook in Task { @MainActor in self?.integrations.noteUnrecognized(hook) } })
        }, onHangUp: { [weak self] id in
            Task { @MainActor in self?.hangUp(id) }
        })
        try server.start()
        self.server = server
        serverError = nil
    }

    /// Binds the socket, retrying with backoff while another process holds it.
    private func listen() async {
        for attempt in 0... {
            if Task.isCancelled { return }
            do {
                try startServer()
                return
            } catch {
                serverError = error.localizedDescription
                try? await Task.sleep(for: .seconds(min(30, 1 << min(attempt, 5))))
                if Task.isCancelled { return }
            }
        }
    }

    /// Runs on the server's queue: map the hook, then either answer passively
    /// or hold the connection for the user's decision. Hooks it cannot read go to `report`.
    nonisolated static func respond(
        to request: HookRequest, answering: Bool, publish: @escaping @Sendable (HookIntake) -> Void,
        report: @Sendable (UnrecognizedHook) -> Void
    ) -> (response: HookServer.Response, publish: @Sendable () -> Void) {
        if request.event == HookRequest.probeEvent { return (.reply(HookRequest.probeResponse), {}) }
        let passive = HookRequest.passiveResponse(provider: request.provider, event: request.event)
        let (mapped, unrecognized) = HookMapper.read(request)
        if let unrecognized { report(unrecognized) }
        guard var intake = mapped else { return (.reply(passive), {}) }
        if !answering, intake.prompt != nil {
            intake.prompt = nil
            intake.events[0].pendingReply = nil
        }
        let response: HookServer.Response = intake.prompt.map { .hold($0.id) } ?? .reply(passive)
        let published = intake
        return (response, { publish(published) })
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
        } else {
            notifications.clear(session.id)
        }
    }

    func canAnswer(_ session: AgentSession) -> Bool {
        session.state == .waitingForUser && session.pendingReply.map { waiters[$0.id] != nil } == true && answering()
    }

    func answer(_ session: AgentSession, _ decision: ReplyDecision) {
        guard canAnswer(session), let reply = session.pendingReply, let waiter = waiters[reply.id],
              store.session(session.id)?.pendingReply?.id == reply.id else { return }
        let output = HookMapper.output(for: decision, provider: waiter.provider, payload: waiter.payload)
        let delivered = server?.answer(reply.id, with: output)
        hangUp(reply.id)
        guard delivered == true else { return }
        // The reducer keeps the session waiting if another connection still needs a decision.
        process(AgentEvent(sessionId: session.id, provider: session.provider, state: .running, activity: decision.summary))
    }

    /// Re-installs hooks after the answer-mode or privacy preference changes.
    func answerModeChanged() {
        if !answering() {
            for id in waiters.keys { release(id) }
        }
        Task { await integrations.refreshAll(answering: answering()) }
    }

    // MARK: Housekeeping

    /// One slow loop for every timer: reconnect grace, Cursor exits, retention.
    private func maintain() async {
        let launched = Date()
        await restoreGrokWorkflows()
        var graceExpired = false
        while !Task.isCancelled {
            if !graceExpired, Date().timeIntervalSince(launched) > Self.reconnectGrace {
                graceExpired = true
                store.completeUnknown()
            }
            store.completeExitedSessions()
            pruneHistory()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func pruneHistory() {
        let days = UserDefaults.standard.integer(forKey: AppPreferences.Key.historyRetentionDays)
        guard let window = SessionHistory.retention(days: days) else { return }
        store.prune(completedBefore: Date().addingTimeInterval(-window))
    }

    private func scheduleSave() {
        guard canSaveHistory, saveTask == nil else { return }
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            saveTask = nil
            let sessions = store.sessions
            historyQueue.async { [history] in
                do { try history.save(sessions) }
                catch { Task { @MainActor in self.historyNotice = "Could not save session history: \(error.localizedDescription)" } }
            }
        }
    }

    /// Only persisted, unverified sessions may take lifecycle evidence from Grok's files.
    private func restoreGrokWorkflows() async {
        let candidates = store.sessions.filter { $0.provider == .grok && $0.state == .unknown }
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

    /// Surface conflicts on launch as well as when choosing a new shortcut.
    @discardableResult
    func setShortcut(_ choice: GlobalShortcutChoice, for slot: GlobalShortcut.Slot) -> Bool {
        let registered = shortcuts?.register(choice, for: slot) == true
        shortcutErrors[slot] = registered ? nil : "\(choice.title) is unavailable. Choose a different shortcut."
        return registered
    }

    /// Shows a session in the notch when it is there, otherwise in Activity Center.
    func present(_ sessionID: String) {
        guard store.session(sessionID) != nil else { return }
        if panel?.isSurfaceEnabled == true, store.group(containing: sessionID)?.isActive == true {
            requestedSession = .notch(sessionID)
            panel?.show()
        } else {
            requestedSession = .activityCenter(sessionID)
            route(.activityCenter(search: false))
        }
    }

    func consumeRequestedSession() {
        requestedSession = nil
    }

    func openActivityCenter(search: Bool = false) {
        if search { searchRequest += 1 }
        route(.activityCenter(search: search))
    }

    func toggleNotch() {
        guard panel?.isSurfaceEnabled == true else { return openActivityCenter() }
        panel?.show()
        notchToggleRequest += 1
    }

    func openSettings(_ pane: SettingsPane? = nil) {
        if let pane { settingsPane = pane }
        route(.settings)
    }
}
