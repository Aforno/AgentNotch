import AgentsNotchCore
import AppKit
import SwiftUI

/// A prompt a hook is blocked on, answered from the notch. A click inside
/// gives it the keyboard: Return allows, Escape denies, digits pick options.
struct PromptView: View {
    let runtime: AppRuntime
    let session: AgentSession
    /// 1-based position among the waiting sessions.
    let position: Int
    let count: Int
    let onPage: (Int) -> Void
    let onOpen: () -> Void

    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var isPrivate = false
    @FocusState private var focused: Bool
    @State private var wantsKeyboard = false

    private var canAnswer: Bool { runtime.canAnswer(session) && !isPrivate }

    var body: some View {
        ScrollingPane {
            HStack(spacing: 8) {
                AttentionLabel(session: session)
                Spacer(minLength: 0)
                if let reply = session.pendingReply, canAnswer {
                    PromptCountdown(createdAt: reply.createdAt)
                }
                if count > 1 {
                    Button { onPage(-1) } label: { Image(systemName: "chevron.left").font(Fonts.glyph) }
                        .buttonStyle(NotchButtonStyle(kind: .glyph(size: 20)))
                        .accessibilityLabel("Previous waiting agent")
                    Text("\(position)/\(count)").font(Fonts.footnoteEmphasis).monospacedDigit()
                        .foregroundStyle(Palette.attention)
                    Button { onPage(1) } label: { Image(systemName: "chevron.right").font(Fonts.glyph) }
                        .buttonStyle(NotchButtonStyle(kind: .glyph(size: 20)))
                        .accessibilityLabel("Next waiting agent")
                }
                Button(action: onOpen) { Image(systemName: "chevron.right").font(Fonts.captionEmphasis) }
                    .buttonStyle(.glyph)
                    .foregroundStyle(Palette.tertiaryText)
                    .accessibilityLabel("Open details")
            }
        } content: {
            if isPrivate {
                Text("Approve in the source app").font(Fonts.bodyEmphasis).foregroundStyle(Palette.secondaryText)
            } else if canAnswer, let reply = session.pendingReply {
                ReplyContent(reply: reply, showsKeys: wantsKeyboard && focused) { runtime.answer(session, $0) }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .background(KeyWindowRequest(active: wantsKeyboard))
        .onHover { inside in
            if !inside { wantsKeyboard = false }
        }
        .simultaneousGesture(TapGesture().onEnded {
            wantsKeyboard = true
            focused = true
        })
        .onKeyPress(phases: .down) { press in
            guard wantsKeyboard, press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
            if count > 1, let step = Self.pageOffset(for: press) {
                onPage(step)
                return .handled
            }
            guard canAnswer, let reply = session.pendingReply,
                  let decision = reply.decision(forKey: press) else { return .ignored }
            runtime.answer(session, decision)
            return .handled
        }
    }

    static func pageOffset(for press: KeyPress) -> Int? {
        if press.key == .leftArrow || press.characters == "[" { return -1 }
        if press.key == .rightArrow || press.characters == "]" { return 1 }
        return nil
    }
}

/// Shows the remaining hook timeout for a held prompt so the user knows before it falls back.
struct PromptCountdown: View {
    let createdAt: Date

    var body: some View {
        TimelineView(.periodic(from: createdAt, by: 1)) { context in
            let remaining = Self.remainingSeconds(since: createdAt, at: context.date)
            Text(Self.formatted(remaining))
                .font(Fonts.mono)
                .monospacedDigit()
                .foregroundStyle(remaining <= 20 ? Palette.attention : Palette.tertiaryText)
                .accessibilityLabel("\(remaining) seconds remaining")
        }
    }

    nonisolated static func remainingSeconds(since createdAt: Date, at now: Date,
                                             budget: Int = HookRequest.answerTimeoutSeconds) -> Int {
        max(0, budget - Int(now.timeIntervalSince(createdAt)))
    }

    nonisolated static func formatted(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let remainder = seconds % 60
        return minutes > 0 ? String(format: "%d:%02d", minutes, remainder) : "\(remainder)s"
    }
}

/// Keep the request and its actions together on every surface where it can be answered.
struct ReplyContent: View {
    let reply: PendingReply
    /// Keycaps show only where the key handler is installed and focused.
    var showsKeys = false
    let answer: (ReplyDecision) -> Void
    @State private var selections: [String: Set<String>] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(reply.title).font(Fonts.subtitle).fixedSize(horizontal: false, vertical: true)
            if let detail = reply.detail {
                Text(detail)
                    .font(Fonts.mono)
                    .foregroundStyle(Palette.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .card(padding: 8)
            }
            actions
        }
    }

    @ViewBuilder private var actions: some View {
        switch reply.kind {
        case .permission:
            buttons(deny: "Deny", allow: "Allow")
        case .plan:
            buttons(deny: "Keep planning", allow: "Start coding")
        case .elicitation:
            HStack(spacing: 8) {
                action("Decline", style: .pill) { answer(.deny) }
                action("Cancel", key: "esc", style: .pill) { answer(.cancel) }
            }
        case let .questions(questions):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(questions) { question in
                    if questions.count > 1 {
                        Text(question.text).font(Fonts.captionEmphasis).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(question.options.enumerated()), id: \.element.id) { index, option in
                        let picked = selections[question.text]?.contains(option.label) == true
                        let key = questions.count == 1 && !question.allowsMultiple && index < 9 ? "\(index + 1)" : nil
                        action(option.label, key: key, style: NotchButtonStyle(kind: picked ? .prominent : .pill, expands: true)) {
                            pick(option.label, in: question)
                            if questions.count == 1, !question.allowsMultiple {
                                answer(.answers([question.text: [option.label]]))
                            }
                        }
                        .accessibilityAddTraits(picked ? .isSelected : [])
                    }
                }
                if questions.count > 1 || questions.contains(where: \.allowsMultiple) {
                    action("Submit answers", style: .prominent) {
                        var answers: [String: [String]] = [:]
                        for question in questions {
                            answers[question.text] = question.options.map(\.label).filter { selections[question.text]?.contains($0) == true }
                        }
                        answer(.answers(answers))
                    }
                        .disabled(!questions.allSatisfy { selections[$0.text]?.isEmpty == false })
                }
            }
        }
    }

    private func buttons(deny: String, allow: String) -> some View {
        HStack(spacing: 8) {
            action(deny, key: "esc", style: .pill) { answer(.deny) }
            action(allow, key: "⏎", style: .prominent) { answer(.allow) }
        }
    }

    private func action(_ title: String, key: String? = nil, style: NotchButtonStyle,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 6) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let key, showsKeys {
                    Text(key)
                        .font(Fonts.footnoteEmphasis)
                        .padding(.horizontal, 3)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .buttonStyle(style)
    }

    private func pick(_ label: String, in question: PromptQuestion) {
        guard question.allowsMultiple else { return selections[question.text] = [label] }
        var picked = selections[question.text, default: []]
        if picked.remove(label) == nil { picked.insert(label) }
        selections[question.text] = picked
    }
}

extension PendingReply {
    /// The monospaced block under the title: the command, file, or plan.
    var detail: String? {
        switch kind {
        case let .permission(detail): detail
        case let .plan(plan): plan
        case .questions, .elicitation: nil
        }
    }

    /// Return allows, Escape denies (or cancels an elicitation), and a digit
    /// picks an option when one single-choice question is the whole prompt.
    func decision(forKey press: KeyPress) -> ReplyDecision? {
        switch (kind, press.key) {
        case (.elicitation, .escape): return .cancel
        case (_, .escape): return .deny
        case (.permission, .return), (.plan, .return): return .allow
        case let (.questions(questions), _):
            guard questions.count == 1, let question = questions.first, !question.allowsMultiple,
                  let number = Int(press.characters), question.options.indices.contains(number - 1) else { return nil }
            return .answers([question.text: [question.options[number - 1].label]])
        default: return nil
        }
    }
}

/// Makes the nonactivating notch panel key while a prompt wants the keyboard,
/// and hands the keyboard back when it no longer does.
private struct KeyWindowRequest: NSViewRepresentable {
    let active: Bool

    @MainActor
    final class Coordinator {
        weak var requestedWindow: NSWindow?

        func releaseFocus() {
            if requestedWindow?.isKeyWindow == true { requestedWindow?.resignKey() }
            requestedWindow = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context _: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard active, let window = view.window else { return context.coordinator.releaseFocus() }
        context.coordinator.requestedWindow = window
        if !window.isKeyWindow { window.makeKey() }
    }

    static func dismantleNSView(_: NSView, coordinator: Coordinator) { coordinator.releaseFocus() }
}
