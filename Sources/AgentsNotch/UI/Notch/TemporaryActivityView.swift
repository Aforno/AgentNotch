import AgentsNotchCore
import SwiftUI

struct TemporaryActivityView: View {
    let session: AgentSession
    let waitingCount: Int

    var body: some View {
        HStack(spacing: DynamicIslandSpacing.related) {
            AttentionSessionLabel(session: session, prominentActivity: true)

            Spacer(minLength: 0)

            if waitingCount > 1 {
                Text("\(waitingCount) waiting")
                    .font(NotchWindowFont.footnoteEmphasis)
                    .foregroundStyle(NotchWindowPalette.attention)
            } else {
                Image(systemName: "arrow.up.right")
                    .font(NotchWindowFont.footnoteEmphasis)
                    .foregroundStyle(NotchWindowPalette.attention)
            }
        }
        .padding(.horizontal, DynamicIslandSpacing.outer)
    }
}

/// State, provider, project, and current activity for a session asking for
/// attention. `prominentActivity` makes the activity the headline.
struct AttentionSessionLabel: View {
    let session: AgentSession
    var prominentActivity = false
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var privacyModeEnabled = false

    var body: some View {
        HStack(spacing: DynamicIslandSpacing.related) {
            StateIndicator(state: session.state, size: 8)
            ProviderIconView(provider: session.provider, size: 14)
                .foregroundStyle(NotchWindowPalette.primaryText)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DynamicIslandSpacing.tight) {
                    Text(session.provider.displayName)
                        .font(NotchWindowFont.captionEmphasis)
                        .foregroundStyle(NotchWindowPalette.primaryText)
                    Text("·")
                        .font(NotchWindowFont.caption)
                        .foregroundStyle(NotchWindowPalette.quaternaryText)
                    Text(projectName)
                        .font(NotchWindowFont.caption)
                        .foregroundStyle(NotchWindowPalette.secondaryText)
                }
                .lineLimit(1)
                Text(privacyModeEnabled ? session.state.displayName : session.currentActivity)
                    .font(prominentActivity ? NotchWindowFont.bodyEmphasis : NotchWindowFont.caption)
                    .foregroundStyle(prominentActivity ? NotchWindowPalette.primaryText : NotchWindowPalette.tertiaryText)
                    .lineLimit(1)
            }
        }
    }

    /// Privacy mode allows the project, but never the task. Without a project
    /// it must not repeat the provider name that already leads the line.
    private var projectName: String {
        session.projectName ?? (privacyModeEnabled ? "Private activity" : session.displayTitle)
    }
}
