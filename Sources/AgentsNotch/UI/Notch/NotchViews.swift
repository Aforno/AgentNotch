import SwiftUI

/// Resting island: aggregate state and count on the left, provider marks on the right.
struct CollapsedView: View {
    let state: AgentState
    let providers: [AgentProvider]
    let count: Int

    var body: some View {
        HStack {
            HStack(spacing: 8) {
                StateIndicator(state: state, size: 7)
                Text("\(count)").font(Fonts.counter).monospacedDigit()
            }
            Spacer()
            ZStack(alignment: .trailing) {
                ForEach(Array(providers.prefix(3).reversed().enumerated()), id: \.element) { index, provider in
                    ProviderIcon(provider: provider, size: 13)
                        .frame(width: 18, height: 18)
                        .background(.black, in: Circle())
                        .offset(x: -CGFloat(min(providers.count, 3) - index - 1) * 5)
                }
            }
            .frame(width: 28, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) active, \(state.displayName): \(providers.map(\.displayName).joined(separator: ", "))")
    }
}

/// Provider, project, and current activity of a session asking for attention.
struct AttentionLabel: View {
    let session: AgentSession
    var prominent = false
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var isPrivate = false

    var body: some View {
        HStack(spacing: 8) {
            StateIndicator(state: session.state, size: 8)
            ProviderIcon(provider: session.provider)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(session.provider.displayName).font(Fonts.captionEmphasis)
                    Text("·").foregroundStyle(Palette.quaternaryText)
                    Text(session.projectName ?? (isPrivate ? "Private activity" : session.displayTitle))
                        .font(Fonts.caption).foregroundStyle(Palette.secondaryText)
                }
                Text(isPrivate ? session.state.displayName : session.activity)
                    .font(prominent ? Fonts.bodyEmphasis : Fonts.caption)
                    .foregroundStyle(prominent ? Palette.primaryText : Palette.tertiaryText)
            }
            .lineLimit(1)
        }
    }
}

/// A waiting session that cannot be answered here; clicking opens its detail.
struct AttentionSummary: View {
    let session: AgentSession
    let waitingCount: Int

    var body: some View {
        HStack(spacing: 8) {
            AttentionLabel(session: session, prominent: true)
            Spacer(minLength: 0)
            Group {
                if waitingCount > 1 { Text("\(waitingCount) waiting") } else { Image(systemName: "arrow.up.right") }
            }
            .font(Fonts.footnoteEmphasis)
            .foregroundStyle(Palette.attention)
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .contentShape(Rectangle())
    }
}

/// The brief "Claude finished · repo" pill after a top-level agent ends.
struct FinishedView: View {
    let session: AgentSession

    var body: some View {
        let failed = session.state == .failed
        let verb = failed ? "failed" : "finished"
        HStack(spacing: 8) {
            Image(systemName: failed ? "xmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Palette.failure : Palette.success)
            ProviderIcon(provider: session.provider)
            Text("\(session.provider.displayName) \(verb)").font(Fonts.captionEmphasis)
            if let project = session.projectName {
                Text("· \(project)").font(Fonts.caption).foregroundStyle(Palette.secondaryText)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").font(Fonts.footnoteEmphasis).foregroundStyle(Palette.tertiaryText)
        }
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 28)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(session.provider.displayName) \(verb)\(session.projectName.map { " in \($0)" } ?? "")")
    }
}

/// A fixed header and footer around scrolling content. Publishes the height
/// that shows everything, so the island grows to fit and scrolls past its cap.
struct ScrollingPane<Header: View, Content: View, Footer: View>: View {
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder var footer: Footer
    @State private var heights: [CGFloat] = [0, 0, 0]

    var body: some View {
        // A padded EmptyView still takes stack spacing. Count only gaps we actually draw.
        let footerGap: CGFloat = heights[2] > 0 ? 12 : 0
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 16).padding(.bottom, 12).onHeightChange { heights[0] = $0 }
            ScrollView {
                content
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onHeightChange { heights[1] = $0 }
            }
            footer.padding(.horizontal, 16).onHeightChange { heights[2] = $0 }.padding(.top, footerGap)
        }
        .padding(.bottom, 16)
        .preference(key: IdealHeight.self, value: heights.reduce(16, +) + footerGap)
    }
}

extension ScrollingPane where Footer == EmptyView {
    init(@ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.init(header: header, content: content, footer: { EmptyView() })
    }
}

private struct IdealHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// Receives the height a `ScrollingPane` inside this view needs.
    func onIdealHeight(_ action: @escaping @MainActor (CGFloat) -> Void) -> some View {
        onPreferenceChange(IdealHeight.self) { height in MainActor.assumeIsolated { action(height) } }
    }
}
