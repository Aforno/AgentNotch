import AppKit
import QuartzCore
import SwiftUI

/// The state glyph, or a compositor-driven spinner while the agent works.
struct StateIndicator: View {
    let state: AgentState
    var size: CGFloat = 12
    @AppStorage(AppPreferences.Key.animationsEnabled) private var animationsEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let content = Group {
            if let symbol = state.symbol {
                Image(systemName: symbol).font(.system(size: size, weight: .bold))
            } else {
                Spinner(color: NSColor(state.color), animates: animationsEnabled && !reduceMotion)
            }
        }
        .foregroundStyle(state.color)
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.displayName)

        if state.needsAttention {
            content.shadow(color: state.color.opacity(0.7), radius: 4)
        } else {
            content
        }
    }
}

/// A Core Animation ring capped to 24fps so ProMotion displays can step down
/// and WindowServer avoids 120Hz compositing. Pauses while displays sleep or
/// the hosting window is occluded; Reduce Motion / disabled animations leave a static ring.
struct Spinner: NSViewRepresentable {
    let color: NSColor
    let animates: Bool

    static let preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
    static let spinAnimationKey = "spin"

    static func makeSpinAnimation() -> CABasicAnimation {
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.toValue = -Double.pi * 2
        spin.duration = 0.9
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        spin.preferredFrameRateRange = preferredFrameRateRange
        return spin
    }

    func makeNSView(context _: Context) -> RingView { RingView() }

    func updateNSView(_ view: RingView, context _: Context) {
        view.configure(color: color, animates: animates)
    }

    static func dismantleNSView(_ view: RingView, coordinator _: ()) {
        view.ring.removeAllAnimations()
    }

    final class RingView: NSView {
        let ring = CAShapeLayer()
        private var wantsAnimation = false
        private var isScreenAsleep = false
        private var isWindowOccluded = false
        // Owned on @MainActor; removed in deinit when the spinner view tears down.
        private nonisolated(unsafe) var sleepObserver: NSObjectProtocol?
        // Owned on @MainActor; removed in deinit when the spinner view tears down.
        private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?
        // Owned on @MainActor; removed in deinit when the spinner view tears down.
        private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            ring.fillColor = nil
            ring.lineCap = .round
            ring.strokeStart = 0.12
            ring.strokeEnd = 0.82
            layer?.addSublayer(ring)

            let workspaceCenter = NSWorkspace.shared.notificationCenter
            sleepObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.setScreenAsleep(true) }
            }
            wakeObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.setScreenAsleep(false) }
            }
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) { nil }

        deinit {
            let workspaceCenter = NSWorkspace.shared.notificationCenter
            if let sleepObserver { workspaceCenter.removeObserver(sleepObserver) }
            if let wakeObserver { workspaceCenter.removeObserver(wakeObserver) }
            if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        }

        var isAnimating: Bool {
            ring.animation(forKey: Spinner.spinAnimationKey) != nil
        }

        func configure(color: NSColor, animates: Bool) {
            ring.strokeColor = color.cgColor
            wantsAnimation = animates
            syncAnimation()
        }

        func setScreenAsleep(_ asleep: Bool) {
            guard isScreenAsleep != asleep else { return }
            isScreenAsleep = asleep
            syncAnimation()
        }

        func setWindowOccluded(_ occluded: Bool) {
            guard isWindowOccluded != occluded else { return }
            isWindowOccluded = occluded
            syncAnimation()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
                self.occlusionObserver = nil
            }
            guard let window else {
                isWindowOccluded = true
                syncAnimation()
                return
            }
            isWindowOccluded = !window.occlusionState.contains(.visible)
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window else { return }
                    self.setWindowOccluded(!window.occlusionState.contains(.visible))
                }
            }
            syncAnimation()
        }

        private func syncAnimation() {
            if wantsAnimation && !isScreenAsleep && !isWindowOccluded {
                if ring.animation(forKey: Spinner.spinAnimationKey) == nil {
                    ring.add(Spinner.makeSpinAnimation(), forKey: Spinner.spinAnimationKey)
                }
            } else {
                ring.removeAnimation(forKey: Spinner.spinAnimationKey)
            }
        }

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

/// Fires only when `ElapsedLabel`'s formatted text will actually change:
/// next whole minute under 1 hour, next whole hour under 24 hours, next whole day beyond.
struct AdaptiveElapsedSchedule: TimelineSchedule {
    let since: Date

    func entries(from startDate: Date, mode _: TimelineScheduleMode) -> Entries {
        Entries(since: since, startDate: startDate)
    }

    struct Entries: Sequence, IteratorProtocol {
        let since: Date
        private var nextDate: Date?

        init(since: Date, startDate: Date) {
            self.since = since
            nextDate = startDate
        }

        mutating func next() -> Date? {
            guard let current = nextDate else { return nil }
            nextDate = AdaptiveElapsedSchedule.nextBoundary(since: since, after: current)
            return current
        }
    }

    nonisolated static func nextBoundary(since: Date, after date: Date) -> Date {
        let elapsed = date.timeIntervalSince(since)
        guard elapsed >= 0 else { return since.addingTimeInterval(60) }
        let step: TimeInterval = switch elapsed {
        case ..<3_600: 60
        case ..<86_400: 3_600
        default: 86_400
        }
        let nextBucket = floor(elapsed / step) + 1
        let candidate = since.addingTimeInterval(nextBucket * step)
        return candidate > date ? candidate : since.addingTimeInterval((nextBucket + 1) * step)
    }
}

/// "4m" ages, or "4m ago" when `phrased`, refreshed only at actual unit boundaries.
struct ElapsedLabel: View {
    let since: Date
    var phrased = false

    var body: some View {
        TimelineView(AdaptiveElapsedSchedule(since: since)) { context in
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
