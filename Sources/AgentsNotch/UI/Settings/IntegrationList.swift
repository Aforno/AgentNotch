import SwiftUI

/// Every provider's hook status with install controls. Setup hides Remove: a
/// first-run window should not offer to undo what it just asked you to install.
struct IntegrationList: View {
    let runtime: AppRuntime
    let allowsRemove: Bool

    var body: some View {
        VStack(spacing: 0) {
            ForEach(AgentProvider.allCases) { provider in
                row(provider)
                if provider != AgentProvider.allCases.last { Hairline() }
            }
        }
        .padding(.horizontal, 14)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func row(_ provider: AgentProvider) -> some View {
        let integrations = runtime.integrations
        let status = integrations.status(of: provider)
        let answering = AppRuntime.answersFromNotch
        return HStack(spacing: 12) {
            ProviderIcon(provider: provider, size: 20).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(provider.displayName).font(Fonts.bodyEmphasis)
                StatusLine(status: status)
                if status.isInstalled, let instructions = provider.hooks.trustInstructions {
                    Text(instructions).font(Fonts.caption).foregroundStyle(Palette.attention)
                }
                if let hook = integrations.unrecognized[provider] {
                    UnrecognizedLine(hook: hook)
                }
                if let result = integrations.testResults[provider] {
                    TestResultLine(result: result)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                if status.isInstalled {
                    Button("Test") { Task { await integrations.test(provider) } }
                        .buttonStyle(.pill)
                } else {
                    Button(status == .notInstalled ? "Install" : "Retry Install") {
                        Task { await integrations.install(provider, answering: answering) }
                    }
                    .buttonStyle(.pill)
                }
                if allowsRemove, status != .notInstalled {
                    Button("Remove", role: .destructive) { Task { await integrations.uninstall(provider) } }
                        .buttonStyle(.destructive)
                }
            }
        }
        .disabled(integrations.busy.contains(provider))
        .padding(.vertical, 10)
    }
}

/// "Unknown event PreCompact · 2m ago  Copy payload": a sign the provider changed its
/// hook format. The copied text is meant for a bug report.
private struct UnrecognizedLine: View {
    let hook: UnrecognizedHook

    var body: some View {
        HStack(spacing: 5) {
            Text(hook.summary).foregroundStyle(Palette.attention)
            Text("·").foregroundStyle(Palette.tertiaryText)
            ElapsedLabel(since: hook.receivedAt, phrased: true)
            Button("Copy payload") {
                let report = "Agent Notch could not read this \(hook.provider.displayName) hook (\(hook.summary)):\n\n"
                    + String(decoding: hook.payload, as: UTF8.self)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
            }
            .buttonStyle(.link)
            .help("The payload can include prompt text. Review it before sharing.")
        }
        .font(Fonts.footnote)
    }
}

private struct TestResultLine: View {
    let result: Integrations.TestResult

    var body: some View {
        switch result {
        case .passed:
            Label("Relay test passed", systemImage: "checkmark.circle.fill")
                .font(Fonts.footnote)
                .foregroundStyle(Palette.success)
        case let .failed(message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(Fonts.footnote)
                .foregroundStyle(Palette.failure)
        }
    }
}

/// "● Connected · last event 2m ago", in the state hues.
private struct StatusLine: View {
    let status: Integrations.Status

    var body: some View {
        let (text, color): (String, Color) = switch status {
        case .notInstalled: ("Not installed", Palette.tertiaryText)
        case .awaitingEvent: ("Installed, no events yet", Palette.attention)
        case .connected: ("Connected", Palette.success)
        case let .failed(error): (error, Palette.failure)
        }
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).foregroundStyle(color).textSelection(.enabled)
            if case let .connected(lastEvent) = status {
                Text("· last event").foregroundStyle(Palette.tertiaryText)
                ElapsedLabel(since: lastEvent, phrased: true)
            }
        }
        .font(Fonts.footnote)
    }
}
