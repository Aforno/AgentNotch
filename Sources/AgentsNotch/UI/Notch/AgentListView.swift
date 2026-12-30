import SwiftUI

/// The hover list: up to three active session groups, with chrome buttons in the menu bar row.
struct AgentListView: View {
    let runtime: AppRuntime
    let groups: [SessionGroup]
    let topInset: CGFloat
    let notchHeight: CGFloat
    let onSelect: (String) -> Void

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                ForEach(groups.prefix(3)) { group in
                    Button { onSelect(group.root.id) } label: { AgentRow(group: group) }
                        .buttonStyle(.row)
                }
                if groups.count > 3 {
                    Button { runtime.openActivityCenter() } label: {
                        Text("+\(groups.count - 3) more in Activity Center")
                            .font(Fonts.footnoteEmphasis)
                            .foregroundStyle(Palette.tertiaryText)
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.row)
                }
            }
            HStack(spacing: 8) {
                if groups.isEmpty { emptyState }
                Spacer(minLength: 0)
                // Centred in the menu bar strip beside the hardware notch.
                Group {
                    Button { runtime.openActivityCenter() } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("Open Activity Center")
                    Button { runtime.openSettings() } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Open Settings")
                }
                .buttonStyle(.glyph)
                .font(Fonts.control)
                .foregroundStyle(Palette.secondaryText)
                .offset(y: notchHeight / 2 - topInset - 14)
            }
            .padding(.horizontal, 16)
            .frame(height: groups.isEmpty ? 44 : 28)
        }
        .padding(.top, topInset)
    }

    /// "Claude finished 2m ago · repo", so an empty list still says what just happened.
    private var emptyState: some View {
        let last = runtime.store.userGroups.map(\.root).filter { !$0.isActive }.max {
            ($0.completedAt ?? $0.updatedAt) < ($1.completedAt ?? $1.updatedAt)
        }
        let title = last.map { session in
            let verb = session.state == .failed ? "failed" : "finished"
            let age = ElapsedLabel.phrase(Date().timeIntervalSince(session.completedAt ?? session.updatedAt))
            return "\(session.provider.displayName) \(verb) \(age)\(session.projectName.map { " · \($0)" } ?? "")"
        } ?? "No active agents"
        return Button { runtime.openActivityCenter() } label: {
            HStack(spacing: 8) {
                Text(title).font(Fonts.bodyEmphasis).foregroundStyle(Palette.tertiaryText)
                Text("Browse recent ›").font(Fonts.footnoteEmphasis).foregroundStyle(Palette.secondaryText)
            }
            .lineLimit(1)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// One session group: its title, project, and the most useful progress line.
struct AgentRow: View {
    let group: SessionGroup
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var isPrivate = false

    private var session: AgentSession { group.root }
    private var subagents: ArraySlice<AgentSession> { group.members.dropFirst() }
    private var waiting: AgentSession? { group.members.first { $0.state == .waitingForUser } }
    private var state: AgentState {
        if waiting != nil { return .waitingForUser }
        return group.members.contains { $0.state == .failed } ? .failed : session.state
    }

    var body: some View {
        HStack(spacing: 12) {
            ProviderIcon(provider: session.provider)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(session.headline(isPrivate: isPrivate)).font(Fonts.rowTitle)
                    if !isPrivate, let project = session.projectName, project != session.headline(isPrivate: false) {
                        Chip(text: project).frame(maxWidth: 132, alignment: .leading).layoutPriority(1)
                    }
                }
                if !isPrivate { progress }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            ElapsedLabel(since: waiting?.updatedAt ?? session.startedAt)
            StateIndicator(state: state)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var progress: some View {
        let active = subagents.count(where: \.isActive)
        Group {
            if let waiting {
                Label(waiting.isSubagent ? "\(waiting.role) needs input" : waiting.activity,
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(Palette.attention)
            } else if let workflow = session.workflows.first {
                let done = workflow.steps.count { $0.status == .completed }
                Text("\(done)/\(workflow.steps.count) \(workflow.steps.current?.title ?? workflow.status.title)")
                    + Text(active > 0 ? "  ⑂ \(active) active" : "").foregroundStyle(Palette.tertiaryText)
            } else if let plan = session.plan, !plan.steps.isEmpty {
                HStack(spacing: 8) {
                    StepStrip(steps: plan.steps)
                    Text(plan.steps.current?.title ?? "Plan")
                }
            } else {
                Text(session.activity)
                    + Text(active > 0 ? "  ⑂ \(active) active" : "").foregroundStyle(Palette.tertiaryText)
            }
        }
        .font(Fonts.body)
        .foregroundStyle(Palette.secondaryText)
    }
}

/// One capsule per step, coloured by status; long plans show a window around the current step.
struct StepStrip: View {
    let steps: [AgentStep]

    var body: some View {
        let current = steps.firstIndex { $0.id == steps.current?.id } ?? 0
        let start = max(0, min(current - 5, steps.count - 6))
        HStack(spacing: 2) {
            ForEach(steps[start..<min(steps.count, start + 6)]) { step in
                Capsule().fill(step.status.color).frame(width: 10, height: 4)
            }
        }
        .accessibilityHidden(true)
    }
}

extension [AgentStep] {
    /// The step to talk about: running, then stuck, then next, then last.
    var current: AgentStep? {
        for status in [StepStatus.inProgress, .failed, .blocked, .pending] {
            if let step = first(where: { $0.status == status }) { return step }
        }
        return last
    }
}
