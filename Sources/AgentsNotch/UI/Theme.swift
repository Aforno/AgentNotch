import SwiftUI

/// True black with white text at four strengths, and five state hues.
enum Palette {
    static let background = Color.black
    static let raised = Color.white.opacity(0.055)
    static let hover = Color.white.opacity(0.075)
    static let raisedStrong = Color.white.opacity(0.1)
    static let pressed = Color.white.opacity(0.135)
    static let hairline = Color.white.opacity(0.08)

    static let primaryText = Color.white.opacity(0.92)
    static let secondaryText = Color.white.opacity(0.68)
    static let tertiaryText = Color.white.opacity(0.5)
    /// Decorative chrome only: separator dots, inactive glyphs.
    static let quaternaryText = Color.white.opacity(0.32)

    /// The signature azure: working, and the fill of primary actions.
    static let active = Color(red: 0.33, green: 0.71, blue: 1.0)
    static let attention = Color.orange
    static let success = Color.green
    static let failure = Color.red
}

/// One type scale for every surface. Text never goes below 10pt.
enum Fonts {
    static let display = Font.system(size: 17, weight: .semibold)
    static let title = Font.system(size: 15, weight: .semibold)
    static let subtitle = Font.system(size: 13, weight: .semibold)
    static let label = Font.system(size: 13, weight: .medium)
    static let rowTitle = Font.system(size: 12, weight: .semibold)
    static let body = Font.system(size: 12)
    static let bodyEmphasis = Font.system(size: 12, weight: .medium)
    static let caption = Font.system(size: 11)
    static let control = Font.system(size: 11, weight: .medium)
    static let captionEmphasis = Font.system(size: 11, weight: .semibold)
    static let footnote = Font.system(size: 10)
    static let footnoteEmphasis = Font.system(size: 10, weight: .semibold)
    static let mono = Font.system(size: 10, design: .monospaced)
    static let counter = Font.system(size: 11, weight: .semibold, design: .rounded)
    /// SF Symbols beside footnote text; never for text.
    static let glyph = Font.system(size: 8, weight: .semibold)
}

extension AgentState {
    /// Hue and glyph. Thinking, editing, and running share the active hue; the
    /// glyph keeps them apart in greyscale. A nil symbol means a spinner.
    private var look: (color: Color, symbol: String?) {
        switch self {
        case .waitingForUser: (Palette.attention, "questionmark")
        case .failed: (Palette.failure, "xmark")
        case .completed: (Palette.success, "checkmark")
        case .editing: (Palette.active, "pencil")
        case .thinking: (Palette.active, "ellipsis")
        case .starting, .running, .executingTool: (Palette.active, nil)
        // A static glyph, so reconnecting never looks like running.
        case .unknown: (Palette.tertiaryText, "arrow.clockwise")
        }
    }

    var color: Color { look.color }
    var symbol: String? { look.symbol }
}

extension StepStatus {
    private var look: (color: Color, symbol: String, title: String) {
        switch self {
        case .pending: (Palette.quaternaryText, "circle", "Pending")
        case .inProgress: (Palette.active, "circle.fill", "In progress")
        case .completed: (Palette.success, "checkmark", "Completed")
        case .failed: (Palette.failure, "xmark", "Failed")
        case .blocked: (Palette.attention, "exclamationmark", "Blocked")
        }
    }

    var color: Color { look.color }
    var symbol: String { look.symbol }
    var title: String { look.title }
}

extension WorkflowStatus {
    var title: String { rawValue.capitalized }
}

/// Every clickable surface in the app: a fill that answers hover and press.
struct NotchButtonStyle: ButtonStyle {
    enum Kind: Equatable {
        /// Full-width list row; the highlight is inset, the content is not.
        case row(inset: CGFloat)
        /// Square icon control.
        case glyph(size: CGFloat)
        case pill
        /// The one default action per surface.
        case prominent
        case destructive
    }

    let kind: Kind
    var expands = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(kind: kind, expands: expands, isPressed: configuration.isPressed, label: configuration.label)
    }

    private struct Surface<Label: View>: View {
        let kind: Kind
        let expands: Bool
        let isPressed: Bool
        let label: Label
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            styled
                .onHover { isHovering = $0 }
                .animation(.easeOut(duration: 0.1), value: isHovering)
        }

        @ViewBuilder private var styled: some View {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            switch kind {
            case let .row(inset):
                label.background(shape.fill(isPressed ? Palette.raisedStrong : isHovering ? Palette.hover : .clear)
                    .padding(.horizontal, inset))
            case let .glyph(size):
                label.frame(width: size, height: size)
                    .background(isPressed ? Palette.raisedStrong : isHovering ? Palette.hover : .clear, in: shape)
                    .contentShape(shape)
            case .pill, .prominent, .destructive:
                label.font(Fonts.control)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(foreground)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .frame(maxWidth: expands ? .infinity : nil, minHeight: 28, alignment: expands ? .leading : .center)
                    .background(fill, in: shape)
                    .overlay(shape.strokeBorder(Palette.hairline))
                    .contentShape(shape)
            }
        }

        private var fill: Color {
            guard isEnabled else { return Palette.raised }
            if kind == .prominent { return Palette.active.opacity(isPressed ? 0.72 : isHovering ? 1 : 0.9) }
            return isPressed ? Palette.raised : isHovering ? Palette.pressed : Palette.raisedStrong
        }

        private var foreground: Color {
            guard isEnabled else { return Palette.tertiaryText }
            return switch kind {
            // The azure is light enough that black reads best on it.
            case .prominent: .black
            case .destructive: Palette.failure
            default: Palette.primaryText
            }
        }
    }
}

extension ButtonStyle where Self == NotchButtonStyle {
    static var row: Self { NotchButtonStyle(kind: .row(inset: 8)) }
    static var glyph: Self { NotchButtonStyle(kind: .glyph(size: 28)) }
    static var pill: Self { NotchButtonStyle(kind: .pill) }
    static var prominent: Self { NotchButtonStyle(kind: .prominent) }
    static var destructive: Self { NotchButtonStyle(kind: .destructive) }
}

extension View {
    /// The black, dark-scheme backdrop of every window.
    func windowSurface() -> some View {
        foregroundStyle(Palette.primaryText)
            .background(Palette.background)
            .preferredColorScheme(.dark)
    }

    /// A borderless raised card, matching the notch's own cards.
    func card(padding: CGFloat = 12) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    /// Reports this view's laid-out height whenever it changes.
    func onHeightChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        onGeometryChange(for: CGFloat.self, of: \.size.height, action: action)
    }
}
