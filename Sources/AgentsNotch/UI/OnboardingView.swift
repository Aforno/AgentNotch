import SwiftUI

/// First-run setup: install observers, then get out of the way.
struct OnboardingView: View {
    let runtime: AppRuntime
    let onDone: () -> Void
    @State private var detectedProviders: [AgentProvider] = []

    var body: some View {
        let detected = detectedProviders.filter { !runtime.integrations.status(of: $0).isInstalled }
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top, spacing: 16) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Agents should find you—not interrupt you").font(Fonts.title)
                            Text("Install one or more local observers, then leave the notch collapsed until an agent needs input.")
                                .font(Fonts.body)
                                .foregroundStyle(Palette.secondaryText)
                        }
                    }
                    HealthMessages(runtime: runtime)
                    if !detected.isEmpty {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Detected on this Mac").font(Fonts.bodyEmphasis)
                                Text(detected.map(\.displayName).joined(separator: ", "))
                                    .font(Fonts.caption)
                                    .foregroundStyle(Palette.secondaryText)
                            }
                            Spacer()
                            Button("Install Detected") {
                                Task { await runtime.integrations.installDetected(answering: AppRuntime.answersFromNotch) }
                            }
                            .buttonStyle(.prominent)
                            .disabled(!runtime.integrations.busy.isEmpty)
                        }
                        .card()
                    }
                    IntegrationList(runtime: runtime, allowsRemove: false)
                    Label("Observers run locally. Agent Notch does not upload source code or session history.",
                          systemImage: "lock")
                        .font(Fonts.footnote)
                        .foregroundStyle(Palette.secondaryText)
                }
                .padding(24)
            }
            Hairline()
            HStack {
                Button("Open Activity Center") { runtime.openActivityCenter() }.buttonStyle(.pill)
                Spacer()
                let connected = AgentProvider.allCases.contains { runtime.integrations.status(of: $0).isInstalled }
                Button(connected ? "Finish Setup" : "Finish without Connecting") {
                    UserDefaults.standard.set(true, forKey: AppPreferences.Key.hasCompletedOnboarding)
                    onDone()
                }
                .buttonStyle(.prominent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(minWidth: 560, minHeight: 420)
        .windowSurface()
        .task {
            let installer = runtime.integrations.installer
            detectedProviders = await Task.detached(priority: .userInitiated) {
                installer.detectedProviders()
            }.value
        }
    }
}
