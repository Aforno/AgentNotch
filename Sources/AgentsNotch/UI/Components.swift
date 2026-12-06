import AppKit
import SwiftUI

/// The state glyph, or a compositor-driven spinner while the agent works.
struct StateIndicator: View {
    let state: AgentState
    var size: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let symbol = state.symbol {
                Image(systemName: symbol).font(.system(size: size, weight: .bold))
            } else {
                Spinner(color: NSColor(state.color), animates: !reduceMotion)
            }
        }
        .foregroundStyle(state.color)
        .frame(width: size, height: size)
        .shadow(color: state.color.opacity(state.needsAttention ? 0.7 : 0), radius: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.displayName)
    }
}

/// A Core Animation ring: the render server spins it, so a busy notch costs no
/// SwiftUI updates. Reduce Motion leaves a static ring.
private struct Spinner: NSViewRepresentable {
    let color: NSColor
    let animates: Bool

    func makeNSView(context _: Context) -> RingView { RingView() }

    func updateNSView(_ view: RingView, context _: Context) {
        view.ring.strokeColor = color.cgColor
        guard animates else { return view.ring.removeAllAnimations() }
        guard view.ring.animation(forKey: "spin") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.toValue = -Double.pi * 2
        spin.duration = 0.9
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        view.ring.add(spin, forKey: "spin")
    }

    final class RingView: NSView {
        let ring = CAShapeLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            ring.fillColor = nil
            ring.lineCap = .round
            ring.strokeStart = 0.12
            ring.strokeEnd = 0.82
            layer?.addSublayer(ring)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        override func layout() {
            super.layout()
            let width = max(1.25, bounds.width * 0.16)
            ring.frame = bounds
            ring.lineWidth = width
            ring.path = CGPath(ellipseIn: bounds.insetBy(dx: width / 2, dy: width / 2), transform: nil)
        }
    }
}

/// A provider's brand mark. Monochrome marks follow the label colour.
struct ProviderIcon: View {
    let provider: AgentProvider
    var size: CGFloat = 14

    var body: some View {
        Group {
            if let image = Self.image(provider) {
                Image(nsImage: image).resizable().renderingMode(image.isTemplate ? .template : .original).scaledToFit()
            } else {
                Image(systemName: "terminal").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @MainActor private static var cache: [AgentProvider: NSImage] = [:]

    /// Xcode compiles the catalog; command-line SwiftPM copies the raw SVGs.
    @MainActor private static func image(_ provider: AgentProvider) -> NSImage? {
        if let cached = cache[provider] { return cached }
        let (set, file, isTemplate) = switch provider {
        case .codex: ("ProviderCodex", "codex.svg", false)
        case .claudeCode: ("ProviderClaudeCode", "clawd.svg", false)
        case .grok: ("ProviderGrok", "grok.svg", true)
        case .openCode: ("ProviderOpenCode", "opencode.svg", true)
        case .geminiCLI: ("ProviderGemini", "gemini.svg", false)
        case .antigravity: ("ProviderAntigravity", "antigravity.svg", true)
        case .cursor: ("ProviderCursor", "cursor.svg", true)
        }
        let bundle = Bundle.main.url(forResource: "AgentsNotch_AgentsNotch", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
        let url = bundle.resourceURL?.appendingPathComponent("ProviderIcons.xcassets/\(set).imageset/\(file)")
        guard let image = bundle.image(forResource: set) ?? url.flatMap(NSImage.init(contentsOf:)) else { return nil }
        image.isTemplate = isTemplate
        cache[provider] = image
        return image
    }
}

/// "4m" ages, or "4m ago" when `phrased`, refreshed twice a minute.
struct ElapsedLabel: View {
    let since: Date
    var phrased = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let age = context.date.timeIntervalSince(since)
            Text(phrased ? Self.phrase(age) : Self.format(age))
                .font(Fonts.footnote)
                .monospacedDigit()
                .foregroundStyle(Palette.tertiaryText)
                .fixedSize()
        }
        .accessibilityHidden(true)
    }

    static func format(_ interval: TimeInterval) -> String {
        let minutes = Int(max(0, interval) / 60)
        return switch minutes {
        case ..<1: "now"
        case ..<60: "\(minutes)m"
        case ..<1440: "\(minutes / 60)h"
        default: "\(minutes / 1440)d"
        }
    }

    static func phrase(_ interval: TimeInterval) -> String {
        let age = format(interval)
        return age == "now" ? "just now" : "\(age) ago"
    }
}

/// A static capsule label for roles and projects.
struct Chip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Fonts.footnoteEmphasis)
            .foregroundStyle(Palette.secondaryText)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Palette.raisedStrong, in: Capsule())
    }
}

/// Sentence-case section heading with an optional muted count.
struct SectionLabel: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(Fonts.captionEmphasis).foregroundStyle(Palette.secondaryText)
            if let trailing { Text(trailing).font(Fonts.footnote).foregroundStyle(Palette.tertiaryText) }
            Spacer(minLength: 0)
        }
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle().fill(Palette.hairline).frame(height: 0.6)
    }
}

extension AgentSession {
    /// The row title. Privacy mode shows only the project.
    func headline(isPrivate: Bool) -> String {
        if isPrivate { return projectName ?? "Private activity" }
        return TaskTitle.displayable(task) ?? (isSubagent ? role : projectName ?? activity)
    }

    /// "Code Reviewer" from `code_reviewer`; subagents without a role read "Subagent".
    var role: String {
        agentRole?.replacing(/[_\-:]/, with: " ").nonEmpty?.capitalized ?? "Subagent"
    }
}
