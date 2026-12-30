import AppKit
import SwiftUI

/// One session pinned open in the notch: its prompt, relatives, plan, workflows, and recent activity.
struct AgentDetailView: View {
    let runtime: AppRuntime
    let session: AgentSession
    let onSelect: (String) -> Void
    let onBack: () -> Void
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var isPrivate = false

    private var parent: AgentSession? {
        session.parentSessionId.flatMap { runtime.store.session($0) }
    }

    private var children: [AgentSession] {
        runtime.store.sessions.filter { $0.parentSessionId == session.id }.sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        ScrollingPane {
            HStack(spacing: 8) {
                Button(action: onBack) { Image(systemName: "chevron.left").font(Fonts.bodyEmphasis) }
                    .buttonStyle(.glyph)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityLabel("Back")
                StateIndicator(state: session.state, size: 8)
                ProviderIcon(provider: session.provider, size: 15)
                Text(session.provider.displayName).font(Fonts.subtitle)
                if session.isSubagent, !isPrivate { Chip(text: session.role) }
                Spacer()
                Text(session.state.displayName)
                    .font(Fonts.footnoteEmphasis)
                    .foregroundStyle(session.state.needsAttention ? Palette.attention : Palette.tertiaryText)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isPrivate ? "Private activity" : session.displayTitle).font(Fonts.title).lineLimit(2)
                    Text(isPrivate ? session.state.displayName : session.activity)
                        .font(Fonts.body).foregroundStyle(Palette.secondaryText).lineLimit(2)
                }
                if let project = session.projectName {
                    Label(project, systemImage: "folder").font(Fonts.control).foregroundStyle(Palette.tertiaryText)
                }
                if isPrivate {
                    Label("Activity details are hidden by Privacy mode", systemImage: "eye.slash")
                        .font(Fonts.control).foregroundStyle(Palette.tertiaryText)
                } else {
                    details
                }
            }
        } footer: {
            let destinations = OpenDestination.all(for: session)
            if !destinations.isEmpty {
                HStack(spacing: 8) {
                    ForEach(destinations) { destination in
                        Button { destination.open() } label: {
                            Label(destination.title, systemImage: destination.systemImage).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(NotchButtonStyle(kind: .pill, expands: true))
                    }
                }
            }
        }
    }

    @ViewBuilder private var details: some View {
        let parentSession = parent
        let childSessions = children
        if runtime.canAnswer(session), let reply = session.pendingReply {
            ReplyContent(reply: reply) { runtime.answer(session, $0) }.id(reply.id)
        }
        if parentSession != nil || !childSessions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                if let parentSession { relative(parentSession, label: "Parent agent", symbol: "arrow.turn.up.left") }
                ForEach(childSessions) { relative($0, label: $0.role, symbol: "arrow.turn.down.right") }
            }
            .card()
        }
        if let plan = session.plan {
            StepList(title: plan.title?.nonEmpty ?? plan.steps.current?.title ?? "Plan",
                     trailing: "\(plan.completedCount)/\(plan.steps.count)", steps: plan.steps)
        }
        ForEach(session.workflows.prefix(2)) { workflow in
            StepList(title: workflow.title, trailing: workflow.status.title, steps: Array(workflow.steps.prefix(4)))
        }
        if !session.recentFiles.isEmpty {
            SectionLabel(title: "Recent files")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(session.recentFiles.prefix(3), id: \.self) { file in
                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: file)) } label: {
                        Label(URL(fileURLWithPath: file).lastPathComponent, systemImage: "doc")
                            .font(Fonts.mono)
                            .foregroundStyle(Palette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NotchButtonStyle(kind: .row(inset: -6)))
                    .disabled(!file.hasPrefix("/"))
                    .help(file)
                }
            }
        }
        if !session.events.isEmpty {
            SectionLabel(title: "Recent activity")
            ForEach(session.events.prefix(4)) { event in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(event.timestamp, style: .time).font(Fonts.mono).foregroundStyle(Palette.quaternaryText)
                        .frame(width: 54, alignment: .leading)
                    Text(event.activity).font(Fonts.footnote).foregroundStyle(Palette.tertiaryText).lineLimit(1)
                }
            }
        }
    }

    private func relative(_ other: AgentSession, label: String, symbol: String) -> some View {
        Button { onSelect(other.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(Palette.tertiaryText)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(Fonts.footnoteEmphasis).foregroundStyle(Palette.secondaryText)
                    Text(other.activity).font(Fonts.footnote).foregroundStyle(Palette.tertiaryText).lineLimit(1)
                }
                Spacer()
                StateIndicator(state: other.state, size: 7)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(NotchButtonStyle(kind: .row(inset: -6)))
    }
}

/// A titled card of steps with status glyphs.
struct StepList: View {
    let title: String
    let trailing: String
    let steps: [AgentStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(Fonts.captionEmphasis).lineLimit(1)
                Spacer()
                Text(trailing).font(Fonts.mono).foregroundStyle(Palette.tertiaryText)
            }
            ForEach(steps) { step in
                Label {
                    Text(step.title)
                        .foregroundStyle(step.status == .completed ? Palette.tertiaryText : Palette.secondaryText)
                } icon: {
                    Image(systemName: step.status.symbol).foregroundStyle(step.status.color)
                }
                .font(Fonts.footnote)
                .accessibilityLabel("\(step.title), \(step.status.title)")
            }
        }
        .card()
    }
}
