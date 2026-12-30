import AppKit
import SwiftUI

/// What the island shows. Earlier cases win when several apply.
enum NotchPresentation: Hashable {
    case detail(String)
    case prompt(String)
    case finished(String)
    case list
    case collapsed
}

/// Value snapshot for the collapsed pill so SwiftUI can skip redraws when
/// background tool events do not change aggregate state, providers, or count.
struct CollapsedNotchDisplay: Equatable {
    let state: AgentState
    let providers: [AgentProvider]
    let count: Int
}

private struct CollapsedNotchHeader: View, Equatable {
    let display: CollapsedNotchDisplay

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.display == rhs.display
    }

    var body: some View {
        CollapsedView(state: display.state, providers: display.providers, count: display.count)
    }
}

/// The island's drawn size. SwiftUI animates between layouts; AppKit only
/// resizes the panel to what `onSizeChange` reports.
private struct Island: Equatable {
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat
}

/// The whole notch surface: picks a presentation from the store and morphs between them.
struct NotchRootView: View {
    let runtime: AppRuntime
    let display: DisplayModel
    let onSizeChange: (CGSize) -> Void

    private var geometry: DisplayGeometry { display.geometry }

    @State private var pointerInside = false
    @State private var isHovering = false
    @State private var selectedID: String?
    /// The waiting session the user paged to; the newest one otherwise.
    @State private var pagedID: String?
    @State private var finishedID: String?
    @State private var drawn: Island?
    @State private var morph = 0
    @State private var measuredHeight: CGFloat = 0
    @State private var glow: Double = 0
    @State private var showingGlow = false
    @State private var glowGeneration = 0
    @State private var clickMonitors: [Any] = []
    @AppStorage(AppPreferences.Key.animationsEnabled) private var animationsEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var store: SessionStore { runtime.store }
    private var motion: Bool { animationsEnabled && !reduceMotion }

    private func island(for presentation: NotchPresentation, activeGroupCount: Int, promptSession: AgentSession?) -> Island {
        let notch = geometry.notchHeight
        switch presentation {
        case .collapsed where activeGroupCount == 0:
            return Island(width: geometry.notchWidth, height: notch, radius: min(10, notch * 0.32))
        case .collapsed:
            let ear = CGFloat(36 + 7 * (String(activeGroupCount).count - 1))
            return Island(width: geometry.notchWidth + ear * 2, height: notch + 2, radius: min(10, (notch + 2) * 0.32))
        case .prompt:
            let height = promptSession?.pendingReply == nil ? 56 : clamped(measuredHeight, 96, 300)
            return Island(width: width(392), height: notch + height, radius: 18)
        case .finished:
            return Island(width: width(320), height: notch + 44, radius: 16)
        case .list:
            let rows = CGFloat(max(1, min(activeGroupCount, 3))) * 44 + (activeGroupCount > 3 ? 30 : 0)
            return Island(width: width(424), height: notch + 20 + rows, radius: 20)
        case .detail:
            return Island(width: width(440), height: notch + clamped(measuredHeight, 164, 420), radius: 21)
        }
    }

    private func width(_ preferred: CGFloat) -> CGFloat {
        max(geometry.notchWidth, min(preferred, geometry.screenFrame.width - 32))
    }

    /// Grows with the content, stops at `maximum`, and never exceeds the display.
    private func clamped(_ measured: CGFloat, _ minimum: CGFloat, _ maximum: CGFloat) -> CGFloat {
        min(max(measured, minimum), min(maximum, geometry.screenFrame.height - geometry.notchHeight - 16))
    }

    struct RenderSnapshot {
        let summary: CollapsedNotchSummary
        let selectedSession: AgentSession?
        let finishedSession: AgentSession?
        let activeGroups: [SessionGroup]
        let attentionSessions: [AgentSession]
        let prompts: [AgentSession]
        let presentation: NotchPresentation
        let activeGroupCount: Int
        let promptSession: AgentSession?
        let attentionIDs: [String]
        let collapsedDisplay: CollapsedNotchDisplay?
    }

    /// Reads ONLY `store.collapsedSummary` when resting collapsed so steady-state
    /// tool events never invalidate `NotchRootView.body`.
    @MainActor
    static func snapshot(
        runtime: AppRuntime, selectedID: String?, isHovering: Bool, finishedID: String?, pagedID: String?
    ) -> RenderSnapshot {
        let store = runtime.store
        let summary = store.collapsedSummary
        if selectedID == nil, !isHovering, finishedID == nil, summary.attentionCount == 0 {
            return RenderSnapshot(
                summary: summary, selectedSession: nil, finishedSession: nil, activeGroups: [],
                attentionSessions: [], prompts: [], presentation: .collapsed,
                activeGroupCount: summary.activeCount, promptSession: nil, attentionIDs: [],
                collapsedDisplay: collapsedDisplay(from: summary)
            )
        }
        let selectedSession = selectedID.flatMap { store.session($0) }
        let finishedSession = finishedID.flatMap { store.session($0) }
        let attentionSessions = store.attentionSessions
        let prompts = attentionSessions.filter { runtime.canAnswer($0) }
        let focusedPrompt = focusedPrompt(from: prompts, pagedID: pagedID)
        let presentation = resolvePresentation(
            selectedSession: selectedSession, focusedPrompt: focusedPrompt, finishedSession: finishedSession,
            attentionSessions: attentionSessions, isHovering: isHovering
        )
        let activeGroups = presentation == .list ? store.userGroups.filter(\.isActive) : []
        let activeGroupCount = presentation == .list ? activeGroups.count : summary.activeCount
        let promptSession: AgentSession? = if case let .prompt(id) = presentation {
            focusedPrompt?.id == id ? focusedPrompt : attentionSessions.first { $0.id == id }
        } else { nil }
        return RenderSnapshot(
            summary: summary, selectedSession: selectedSession, finishedSession: finishedSession,
            activeGroups: activeGroups, attentionSessions: attentionSessions, prompts: prompts,
            presentation: presentation, activeGroupCount: activeGroupCount, promptSession: promptSession,
            attentionIDs: attentionSessions.map(\.id),
            collapsedDisplay: presentation == .collapsed ? collapsedDisplay(from: summary) : nil
        )
    }

    var body: some View {
        let state = Self.snapshot(
            runtime: runtime, selectedID: selectedID, isHovering: isHovering, finishedID: finishedID, pagedID: pagedID
        )
        let currentPresentation = state.presentation
        let targetIsland = island(for: currentPresentation, activeGroupCount: state.activeGroupCount, promptSession: state.promptSession)
        let shown = drawn ?? targetIsland

        GeometryReader { container in
            ZStack(alignment: .top) {
                NotchShape(bottomRadius: shown.radius)
                    .fill(Palette.background)
                    .overlay {
                        if showingGlow {
                            NotchShape(bottomRadius: shown.radius, openTop: true)
                                .stroke(Palette.attention.opacity(0.9 * glow), lineWidth: 3)
                                .blur(radius: 2)
                        }
                    }
                content(for: state)
                    .padding(.top, currentPresentation == .list || currentPresentation == .collapsed ? 0 : geometry.notchHeight + 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                    .id(currentPresentation)
            }
            .frame(width: shown.width, height: shown.height, alignment: .top)
            .clipShape(NotchShape(bottomRadius: shown.radius))
            .contentShape(NotchShape(bottomRadius: shown.radius))
            // The panel snaps to the union of old and new sizes; pin to its centre.
            .position(x: container.size.width / 2, y: shown.height / 2)
            .onHover { pointerInside = $0 }
        }
        .ignoresSafeArea()
        .onAppear {
            drawn = targetIsland
            onSizeChange(CGSize(width: targetIsland.width, height: targetIsland.height))
        }
        .onChange(of: targetIsland) { _, next in morph(to: next) }
        .task(id: pointerInside) { await hoverIntent() }
        .task(id: finishedID) {
            guard finishedID != nil else { return }
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled { animate { finishedID = nil } }
        }
        .task(id: glowGeneration) {
            guard glowGeneration > 0, showingGlow else { return }
            let generation = glowGeneration
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, glowGeneration == generation else { return }
            withAnimation(.easeOut(duration: 1.4)) {
                glow = 0
            } completion: {
                if glowGeneration == generation { showingGlow = false }
            }
        }
        .onChange(of: state.summary.finishedAnnouncement) { _, announcement in
            guard !isHovering, selectedID == nil, state.summary.attentionCount == 0,
                  let id = announcement?.sessionID else { return }
            animate { finishedID = id }
        }
        .onChange(of: state.attentionIDs) { previous, current in
            if !Set(current).subtracting(previous).isEmpty, motion {
                glowGeneration += 1
                showingGlow = true
                glow = 1
            }
            if let pagedID, !state.prompts.contains(where: { $0.id == pagedID }) { self.pagedID = nil }
        }
        .onChange(of: state.selectedSession?.id) {
            if selectedID != nil, state.selectedSession == nil { dismiss() }
        }
        .onChange(of: !runtime.surfaceHidden && (selectedID != nil || isHovering), initial: true) { _, watching in watchOutsideClicks(watching) }
        .onDisappear { watchOutsideClicks(false) }
        .onChange(of: runtime.requestedSession, initial: true) { _, destination in
            guard case let .notch(id) = destination, store.session(id) != nil else { return }
            animate { selectedID = id }
            runtime.consumeRequestedSession()
        }
        .onChange(of: runtime.notchToggleRequest) {
            animate {
                finishedID = nil
                if selectedID != nil || isHovering {
                    selectedID = nil
                    isHovering = false
                } else {
                    isHovering = true
                }
            }
        }
    }

    @ViewBuilder
    private func content(for state: RenderSnapshot) -> some View {
        switch state.presentation {
        case .collapsed:
            if let collapsedDisplay = state.collapsedDisplay {
                CollapsedNotchHeader(display: collapsedDisplay).equatable()
            }
        case let .prompt(id):
            if let session = state.attentionSessions.first(where: { $0.id == id }) ?? store.session(id) {
                if let reply = session.pendingReply, runtime.canAnswer(session) {
                    PromptView(
                        runtime: runtime, session: session,
                        position: (state.prompts.firstIndex { $0.id == id } ?? 0) + 1,
                        count: state.prompts.count,
                        onPage: page, onOpen: { animate { selectedID = id } }
                    )
                    .id(reply.id)
                    .onIdealHeight { measuredHeight = $0 + 8 }
                } else {
                    Button { animate { selectedID = id } } label: {
                        AttentionSummary(session: session, waitingCount: state.attentionSessions.count)
                    }
                    .buttonStyle(.plain)
                }
            }
        case let .finished(id):
            if let session = state.finishedSession ?? store.session(id) {
                Button {
                    finishedID = nil
                    runtime.present(id)
                } label: { FinishedView(session: session) }
                    .buttonStyle(.plain)
            }
        case .list:
            AgentListView(runtime: runtime, groups: state.activeGroups, topInset: geometry.notchHeight + 8,
                          notchHeight: geometry.notchHeight) { id in animate { selectedID = id } }
        case let .detail(id):
            if let session = state.selectedSession ?? store.session(id) {
                AgentDetailView(runtime: runtime, session: session,
                                onSelect: { next in animate { selectedID = next } },
                                onBack: { animate { selectedID = nil } })
                    .onIdealHeight { measuredHeight = $0 + 8 }
            }
        }
    }

    nonisolated static func focusedPrompt(from prompts: [AgentSession], pagedID: String?) -> AgentSession? {
        if let pagedID, let match = prompts.first(where: { $0.id == pagedID }) { return match }
        return prompts.first
    }

    nonisolated static func resolvePresentation(
        selectedSession: AgentSession?,
        focusedPrompt: AgentSession?,
        finishedSession: AgentSession?,
        attentionSessions: [AgentSession],
        isHovering: Bool
    ) -> NotchPresentation {
        if let selectedSession { return .detail(selectedSession.id) }
        if let focusedPrompt { return .prompt(focusedPrompt.id) }
        if let finishedSession, attentionSessions.isEmpty, finishedSession.state.isTerminal {
            return .finished(finishedSession.id)
        }
        if isHovering { return .list }
        return attentionSessions.first.map { .prompt($0.id) } ?? .collapsed
    }

    nonisolated static func collapsedDisplay(from summary: CollapsedNotchSummary) -> CollapsedNotchDisplay? {
        guard summary.activeCount > 0, let state = summary.collapsedState else { return nil }
        return CollapsedNotchDisplay(state: state, providers: summary.activeProviders, count: summary.activeCount)
    }

    /// Waiting outranks running; `unknown` shows only when nothing is known to work.
    nonisolated static func collapsedDisplay(activeSessions: [AgentSession], activeGroupCount: Int) -> CollapsedNotchDisplay? {
        guard activeGroupCount > 0 else { return nil }
        let state: AgentState
        if activeSessions.contains(where: { $0.state == .waitingForUser }) {
            state = .waitingForUser
        } else if !activeSessions.isEmpty, activeSessions.allSatisfy({ $0.state == .unknown }) {
            state = .unknown
        } else {
            state = .running
        }
        var seen = Set<AgentProvider>()
        let providers = activeSessions
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(\.provider)
            .filter { seen.insert($0).inserted }
        return CollapsedNotchDisplay(state: state, providers: providers, count: activeGroupCount)
    }

    /// Reserves the union of both sizes, springs to the new one, then settles the panel.
    private func morph(to next: Island) {
        let from = drawn ?? next
        guard from != next else { return }
        morph += 1
        let generation = morph
        let final = CGSize(width: next.width, height: next.height)
        guard motion else {
            drawn = next
            return onSizeChange(final)
        }
        onSizeChange(CGSize(width: max(from.width, next.width), height: max(from.height, next.height)))
        let grows = next.width > from.width || next.height > from.height
        withAnimation(grows ? .spring(response: 0.38, dampingFraction: 0.78) : .spring(response: 0.3, dampingFraction: 0.92)) {
            drawn = next
        } completion: {
            if generation == morph { onSizeChange(final) }
        }
    }

    /// A short delay keeps a pointer passing to a neighbouring menu item from opening the list.
    /// A pinned detail ignores hover until it is dismissed.
    private func hoverIntent() async {
        guard selectedID == nil, pointerInside != isHovering else { return }
        try? await Task.sleep(for: .milliseconds(pointerInside ? 150 : 110))
        if !Task.isCancelled, selectedID == nil { animate { isHovering = pointerInside } }
    }

    private func animate(_ change: () -> Void) {
        if motion {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85), change)
        } else {
            change()
        }
    }

    /// Steps through waiting sessions, wrapping at either end.
    private func page(_ offset: Int) {
        let waiting = store.attentionSessions.filter { runtime.canAnswer($0) }
        guard waiting.count > 1, let current = Self.focusedPrompt(from: waiting, pagedID: pagedID),
              let index = waiting.firstIndex(where: { $0.id == current.id }) else { return }
        animate { pagedID = waiting[(index + offset + waiting.count) % waiting.count].id }
    }

    private func dismiss() {
        animate {
            selectedID = nil
            isHovering = false
        }
    }

    /// Global monitors miss clicks in our own Settings and Activity Center windows.
    private func watchOutsideClicks(_ watching: Bool) {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors.removeAll()
        guard watching else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { _ in
            MainActor.assumeIsolated { dismiss() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: clicks) { event in
            if !(event.window is NotchPanel) { MainActor.assumeIsolated { dismiss() } }
            return event
        }
        clickMonitors = [global, local].compactMap { $0 }
    }
}
