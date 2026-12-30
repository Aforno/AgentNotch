import AppKit
import SwiftUI

/// Everything known about one session: prompt, plan, workflows, relatives, files, and its event timeline.
struct ActivityDetailView: View, Equatable {
    let runtime: AppRuntime
    let session: AgentSession
    let onSelect: (String) -> Void
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var isPrivate = false

    private var store: SessionStore { runtime.store }

    /// The reveal action writes through the same window's bindings across filter changes.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.runtime === rhs.runtime && lhs.session == rhs.session
    }

    private var relatives: [(label: String, session: AgentSession)] {
        let parent = store.parent(of: session).map { ("Parent", $0) }
        let children = store.children(of: session).map { ($0.role, $0) }
        return (parent.map { [$0] } ?? []) + children
    }

    var body: some View {
        let groupRelatives = relatives
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if !isPrivate, runtime.canAnswer(session), let reply = session.pendingReply {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            SectionLabel(title: "Waiting for answer")
                            Spacer()
                            PromptCountdown(createdAt: reply.createdAt)
                        }
                        ReplyContent(reply: reply) { runtime.answer(session, $0) }.id(reply.id)
                    }
                    .card()
                }
                if let plan = session.plan {
                    StepList(title: plan.title?.nonEmpty ?? "Plan", trailing: "\(plan.completedCount)/\(plan.steps.count)",
                             steps: plan.steps)
                }
                ForEach(session.workflows) { workflow in
                    StepList(title: workflow.title, trailing: workflow.status.title, steps: workflow.steps)
                }
                if !groupRelatives.isEmpty {
                    section("Agent group", count: groupRelatives.count) {
                        ForEach(groupRelatives, id: \.session.id) { relative in
                            Button { onSelect(relative.session.id) } label: {
                                HStack(spacing: 9) {
                                    ProviderIcon(provider: relative.session.provider, size: 15)
                                    Chip(text: relative.label)
                                    Text(relative.session.displayTitle).foregroundStyle(Palette.secondaryText).lineLimit(1)
                                    Spacer()
                                    StateIndicator(state: relative.session.state, size: 8)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !session.recentFiles.isEmpty {
                    section("Recent files", count: session.recentFiles.count) {
                        ForEach(session.recentFiles, id: \.self) { path in
                            Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                                Label(URL(fileURLWithPath: path).lastPathComponent, systemImage: "doc")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!path.hasPrefix("/"))
                            .help(path)
                        }
                    }
                }
                section("Recent events", count: session.events.count) {
                    ForEach(Self.timeline(session.events), id: \.event.id) { row in
                        let state = row.event.state
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: state.symbol ?? "circle.fill").font(Fonts.footnoteEmphasis)
                                .foregroundStyle(state.color).frame(width: 14)
                            Text(row.event.timestamp, style: .time).font(Fonts.mono).foregroundStyle(Palette.tertiaryText)
                                .frame(width: 54, alignment: .leading)
                            Text(row.event.activity)
                            Spacer(minLength: 8)
                            if row.duration >= 1 {
                                Text(Duration.seconds(row.duration.rounded()).formatted(.units(width: .narrow)))
                                    .font(Fonts.footnote).foregroundStyle(Palette.tertiaryText).monospacedDigit()
                            }
                        }
                    }
                }
            }
            .font(Fonts.caption)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 16) {
                Text(session.displayTitle).font(Fonts.display).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    let summary = Self.markdownSummary(for: session)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary, forType: .string)
                } label: { Label("Copy Summary", systemImage: "doc.on.doc") }
                    .buttonStyle(.pill)
                ForEach(OpenDestination.all(for: session)) { destination in
                    Button { destination.open() } label: { Label(destination.title, systemImage: destination.systemImage) }
                        .buttonStyle(.pill)
                }
            }
            HStack(spacing: 6) {
                ProviderIcon(provider: session.provider, size: 13)
                Text(session.provider.displayName)
                Text("·").foregroundStyle(Palette.quaternaryText)
                StateIndicator(state: session.state, size: 8)
                Text(session.state.displayName).foregroundStyle(session.state.color)
                Text("·").foregroundStyle(Palette.quaternaryText)
                ElapsedLabel(since: session.updatedAt, phrased: true)
                if session.isActive {
                    TimelineView(.periodic(from: session.startedAt, by: 1)) { context in
                        durationLabel(at: context.date)
                    }
                } else {
                    durationLabel(at: session.completedAt ?? session.updatedAt)
                }
            }
            .foregroundStyle(Palette.secondaryText)
            Text(session.activity).font(Fonts.body).foregroundStyle(Palette.secondaryText)
            if let cwd = session.cwd {
                Label(cwd, systemImage: "folder").font(Fonts.mono).foregroundStyle(Palette.tertiaryText).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func durationLabel(at date: Date) -> some View {
        if let duration = Self.durationSummary(for: session, at: date) {
            HStack(spacing: 6) {
                Text("·").foregroundStyle(Palette.quaternaryText)
                Text(duration).monospacedDigit()
            }
        }
    }

    private func section(_ title: String, count: Int, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionLabel(title: title, trailing: "\(count)")
            VStack(alignment: .leading, spacing: 9) { content() }.card()
        }
    }

    nonisolated static func durationSummary(for session: AgentSession, at now: Date = Date()) -> String? {
        let total = session.totalDuration(at: now)
        guard total >= 1 else { return nil }
        let totalText = Duration.seconds(total.rounded()).formatted(.units(width: .narrow))
        let waiting = session.totalWaitingDuration(at: now)
        guard waiting >= 1 else { return "Ran \(totalText)" }
        let waitingText = Duration.seconds(waiting.rounded()).formatted(.units(width: .narrow))
        return "Ran \(totalText) (\(waitingText) waiting)"
    }

    nonisolated static func markdownSummary(for session: AgentSession, at now: Date = Date()) -> String {
        var lines = ["## \(session.displayTitle)"]
        var meta = [session.provider.displayName, session.state.displayName]
        if let project = session.projectName { meta.append(project) }
        if let duration = durationSummary(for: session, at: now) { meta.append(duration) }
        lines.append(meta.joined(separator: " · "))
        if let activity = session.activity.nonEmpty {
            lines.append("")
            lines.append(activity)
        }
        if let plan = session.plan, !plan.steps.isEmpty {
            lines.append("")
            lines.append("### Plan (\(plan.completedCount)/\(plan.steps.count))")
            for step in plan.steps {
                let mark = step.status == .completed ? "x" : " "
                lines.append("- [\(mark)] \(step.title)")
            }
        }
        if !session.recentFiles.isEmpty {
            lines.append("")
            lines.append("### Files")
            for file in session.recentFiles {
                lines.append("- `\(file)`")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Events newest first, with each tool call's start folded into its finish.
    nonisolated static func timeline(_ events: [AgentEvent]) -> [(event: AgentEvent, duration: TimeInterval)] {
        var rows: [(event: AgentEvent, duration: TimeInterval)] = []
        var finishes: [String: Int] = [:]
        for event in events {
            if event.hook == .preToolUse {
                let index: Int?
                if let id = event.toolCallID {
                    index = finishes.removeValue(forKey: id)
                } else if let last = rows.last, last.event.toolCallID == nil, last.event.tool == event.tool,
                          last.event.hook == .postToolUse || last.event.hook == .postToolUseFailure, last.duration == 0 {
                    index = rows.indices.last
                } else {
                    index = nil
                }
                if let index {
                    rows[index].duration = rows[index].event.timestamp.timeIntervalSince(event.timestamp)
                    continue
                }
            }
            if let id = event.toolCallID, event.hook == .postToolUse || event.hook == .postToolUseFailure {
                finishes[id] = rows.count
            }
            rows.append((event, 0))
        }
        return rows
    }
}
