import AppKit
import SwiftUI

/// What the island shows. Earlier cases win when several apply.
private enum Presentation: Hashable {
    case detail(String)
    case prompt(String)
    case finished(String)
    case list
    case collapsed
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
    @State private var clickMonitors: [Any] = []
    @AppStorage(AppPreferences.Key.animationsEnabled) private var animationsEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var store: SessionStore { runtime.store }
    private var motion: Bool { animationsEnabled && !reduceMotion }
    private var activeGroups: [SessionGroup] { store.userGroups.filter(\.isActive) }
    /// Passive alerts have no pager. They must not cover an actionable request.
    private var prompts: [AgentSession] { store.attentionSessions.filter { runtime.canAnswer($0) } }
    private var focusedPrompt: AgentSession? { prompts.first { $0.id == pagedID } ?? prompts.first }

    private var presentation: Presentation {
        if let selectedID, store.session(selectedID) != nil { return .detail(selectedID) }
        if let session = focusedPrompt { return .prompt(session.id) }
        if store.attentionSessions.isEmpty, let finishedID, store.session(finishedID)?.state.isTerminal == true {
            return .finished(finishedID)
        }
        if isHovering { return .list }
        return store.attentionSessions.first.map { .prompt($0.id) } ?? .collapsed
    }

    private var island: Island {
        let notch = geometry.notchHeight
        switch presentation {
        case .collapsed where activeGroups.isEmpty:
            return Island(width: geometry.notchWidth, height: notch, radius: min(10, notch * 0.32))
        case .collapsed:
            let ear = CGFloat(36 + 7 * (String(activeGroups.count).count - 1))
            return Island(width: geometry.notchWidth + ear * 2, height: notch + 2, radius: min(10, (notch + 2) * 0.32))
        case let .prompt(id):
            let height = store.session(id)?.pendingReply == nil ? 56 : clamped(measuredHeight, 96, 300)
            return Island(width: width(392), height: notch + height, radius: 18)
        case .finished:
            return Island(width: width(320), height: notch + 44, radius: 16)
        case .list:
            let rows = CGFloat(max(1, min(activeGroups.count, 3))) * 44 + (activeGroups.count > 3 ? 30 : 0)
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

    var body: some View {
        let shown = drawn ?? island
        GeometryReader { container in
            ZStack(alignment: .top) {
                NotchShape(bottomRadius: shown.radius)
                    .fill(Palette.background)
                    .overlay {
                        NotchShape(bottomRadius: shown.radius, openTop: true)
                            .stroke(Palette.attention.opacity(0.9 * glow), lineWidth: 3)
                            .blur(radius: 2)
                    }
                content
                    .padding(.top, presentation == .list || presentation == .collapsed ? 0 : geometry.notchHeight + 8)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                    .id(presentation)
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
            drawn = island
            onSizeChange(CGSize(width: island.width, height: island.height))
        }
        .onChange(of: island) { morph(to: island) }
        .task(id: pointerInside) { await hoverIntent() }
        .task(id: finishedID) {
            guard finishedID != nil else { return }
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled { animate { finishedID = nil } }
        }
        .onChange(of: store.activeSessions.filter { $0.state != .unknown }.map(\.id)) { previous, current in
            announceFinished(Set(previous).subtracting(current))
        }
        .onChange(of: store.attentionSessions.map(\.id)) { previous, current in
            if !Set(current).subtracting(previous).isEmpty, motion {
                glow = 1
                withAnimation(.easeOut(duration: 1.4).delay(0.25)) { glow = 0 }
            }
            if let pagedID, !prompts.contains(where: { $0.id == pagedID }) { self.pagedID = nil }
        }
        .onChange(of: store.session(selectedID)?.id) {
            if let selectedID, store.session(selectedID) == nil { dismiss() }
        }
        .onChange(of: selectedID != nil || isHovering, initial: true) { _, watching in watchOutsideClicks(watching) }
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

    @ViewBuilder private var content: some View {
        switch presentation {
        case .collapsed:
            if !activeGroups.isEmpty {
                CollapsedView(state: collapsedState, providers: store.activeProviders, count: activeGroups.count)
            }
        case let .prompt(id):
            if let session = store.session(id) {
                if let reply = session.pendingReply, runtime.canAnswer(session) {
                    PromptView(
                        runtime: runtime, session: session,
                        position: (prompts.firstIndex { $0.id == id } ?? 0) + 1,
                        count: prompts.count,
                        onPage: page, onOpen: { animate { selectedID = id } }
                    )
                    .id(reply.id)
                    .onIdealHeight { measuredHeight = $0 + 8 }
                } else {
                    Button { animate { selectedID = id } } label: {
                        AttentionSummary(session: session, waitingCount: store.attentionSessions.count)
                    }
                    .buttonStyle(.plain)
                }
            }
        case let .finished(id):
            if let session = store.session(id) {
                Button {
                    finishedID = nil
                    runtime.present(id)
                } label: { FinishedView(session: session) }
                    .buttonStyle(.plain)
            }
        case .list:
            AgentListView(runtime: runtime, groups: activeGroups, topInset: geometry.notchHeight + 8,
                          notchHeight: geometry.notchHeight) { id in animate { selectedID = id } }
        case let .detail(id):
            if let session = store.session(id) {
                AgentDetailView(runtime: runtime, session: session,
                                onSelect: { next in animate { selectedID = next } },
                                onBack: { animate { selectedID = nil } })
                    .onIdealHeight { measuredHeight = $0 + 8 }
            }
        }
    }

    /// Waiting outranks running; `unknown` shows only when nothing is known to work.
    private var collapsedState: AgentState {
        let states = Set(store.activeSessions.map(\.state))
        if states.contains(.waitingForUser) { return .waitingForUser }
        return states == [.unknown] ? .unknown : .running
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

    /// Briefly announces the newest top-level session that just ended.
    private func announceFinished(_ ended: Set<String>) {
        guard !isHovering, selectedID == nil, store.attentionSessions.isEmpty else { return }
        let finished = ended.compactMap(store.session)
            .filter { !$0.isSubagent && !$0.isInternalHelper && $0.state.isTerminal }
            .max { $0.updatedAt < $1.updatedAt }
        if let finished { animate { finishedID = finished.id } }
    }

    /// Steps through waiting sessions, wrapping at either end.
    private func page(_ offset: Int) {
        let waiting = prompts
        guard waiting.count > 1, let current = focusedPrompt,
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
