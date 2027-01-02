import ServiceManagement
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, alerts, integrations

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .alerts: "Alerts & Privacy"
        case .integrations: "Integrations"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .alerts: "bell.badge"
        case .integrations: "point.3.connected.trianglepath.dotted"
        }
    }
}

/// Settings: a tab strip over one scrolling pane. Preference changes are pushed to the runtime here.
struct SettingsView: View {
    @Bindable var runtime: AppRuntime

    @AppStorage(AppPreferences.Key.notchEnabled) private var notchEnabled = true
    @AppStorage(AppPreferences.Key.displayPreference) private var display = DisplayPreference.primary
    @AppStorage(AppPreferences.Key.showVirtualNotch) private var virtualNotch = false
    @AppStorage(AppPreferences.Key.hideInFullscreen) private var hideInFullscreen = false
    @AppStorage(AppPreferences.Key.animationsEnabled) private var animations = true
    @AppStorage(AppPreferences.Key.globalActivityShortcut) private var shortcut = GlobalShortcutChoice.off
    @AppStorage(AppPreferences.Key.globalNotchShortcut) private var notchShortcut = GlobalShortcutChoice.off
    @AppStorage(AppPreferences.Key.attentionNotificationsEnabled) private var notifyAttention = false
    @AppStorage(AppPreferences.Key.attentionNotificationSoundEnabled) private var notifySound = false
    @AppStorage(AppPreferences.Key.failureNotificationsEnabled) private var notifyFailure = false
    @AppStorage(AppPreferences.Key.completionNotificationsEnabled) private var notifyCompletion = false
    @AppStorage(AppPreferences.Key.answerFromNotchEnabled) private var answerFromNotch = false
    @AppStorage(AppPreferences.Key.privacyModeEnabled) private var privacy = false
    @AppStorage(AppPreferences.Key.historyRetentionDays) private var retentionDays = 7
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var message: String?
    @State private var confirmsClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(SettingsPane.allCases) { pane in
                    Button { runtime.settingsPane = pane } label: {
                        Label(pane.title, systemImage: pane.symbol).padding(.horizontal, 10).frame(height: 26)
                            .background(runtime.settingsPane == pane ? Palette.raisedStrong : .clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(NotchButtonStyle(kind: .row(inset: 0)))
                    .font(Fonts.control)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HealthMessages(runtime: runtime)
                    if let message { Notice(text: message, symbol: "exclamationmark.triangle.fill", color: Palette.attention) }
                    switch runtime.settingsPane {
                    case .general: general
                    case .alerts: alerts
                    case .integrations: IntegrationList(runtime: runtime, allowsRemove: true)
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .windowSurface()
        .onChange(of: notchEnabled) { runtime.panel?.refresh() }
        .onChange(of: display) { runtime.panel?.refresh() }
        .onChange(of: virtualNotch) { runtime.panel?.refresh() }
        .onChange(of: hideInFullscreen) { runtime.panel?.refresh() }
        .onChange(of: answerFromNotch) { runtime.answerModeChanged() }
        .onChange(of: privacy) { runtime.answerModeChanged() }
        .onChange(of: retentionDays) { runtime.pruneHistory() }
        .onChange(of: notifyAttention) {
            guard notifyAttention else { return }
            Task {
                notifyAttention = await runtime.notifications.requestAuthorization()
                message = notifyAttention ? nil : "Notifications are off in System Settings. The notch still shows attention."
            }
        }
        .confirmationDialog("Clear finished session history?", isPresented: $confirmsClear) {
            Button("Clear History", role: .destructive) { runtime.store.update { $0.removeAll { !$0.isActive } } }
        } message: {
            Text("Active and waiting sessions are kept.")
        }
    }

    @ViewBuilder private var general: some View {
        SettingsSection("Notch") {
            Toggle("Show notch surface", isOn: $notchEnabled)
            LabeledContent("Show the notch on") {
                Picker("Show the notch on", selection: $display) {
                    ForEach(DisplayPreference.allCases) { Text($0.title).tag($0) }
                }
            }
            Toggle("Virtual notch", isOn: $virtualNotch)
                .settingsDetail("For displays without a camera housing.")
            Toggle("Hide in fullscreen", isOn: $hideInFullscreen)
                .settingsDetail("Keeps the notch off fullscreen spaces such as video and presentations.")
            Toggle("Animate transitions", isOn: $animations)
        }
        SettingsSection("System") {
            Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { setLaunchAtLogin($0) }))
            shortcutPicker("Global activity shortcut", .activityCenter, $shortcut, excluding: notchShortcut)
                .settingsDetail(runtime.shortcutErrors[.activityCenter] ?? "Opens Activity Center from any app.")
            shortcutPicker("Global notch shortcut", .notchToggle, $notchShortcut, excluding: shortcut)
                .settingsDetail(runtime.shortcutErrors[.notchToggle] ?? "Expands or collapses the notch from any app.")
        }
        UpdateSection(updates: runtime.updates)
        Button("Quit Agent Notch") { NSApp.terminate(nil) }.buttonStyle(.pill)
    }

    private func shortcutPicker(_ title: String, _ slot: GlobalShortcut.Slot, _ choice: Binding<GlobalShortcutChoice>,
                                excluding other: GlobalShortcutChoice) -> some View {
        let options = GlobalShortcutChoice.allCases.filter { $0 == .off || $0 != other || $0 == choice.wrappedValue }
        return LabeledContent(title) {
            Picker(title, selection: Binding(get: { choice.wrappedValue }, set: { value in
                if runtime.setShortcut(value, for: slot) { choice.wrappedValue = value }
            })) {
                ForEach(options) { Text($0.title).tag($0) }
            }
        }
    }

    @ViewBuilder private var alerts: some View {
        SettingsSection("Attention") {
            Toggle("Attention notifications", isOn: $notifyAttention)
                .settingsDetail("Post a macOS notification when an agent needs input.")
            Toggle("Notification sound", isOn: $notifySound).disabled(!notifyAttention)
            Toggle("Failure notifications", isOn: $notifyFailure)
                .settingsDetail("Routine activity never notifies.")
                .disabled(!notifyAttention)
            Toggle("Long-task completion notifications", isOn: $notifyCompletion)
                .settingsDetail("Notify when a top-level task finishes after running for at least a minute.")
                .disabled(!notifyAttention)
            Toggle("Answer from the notch", isOn: $answerFromNotch)
                .settingsDetail("Show Deny and Allow on Codex, Claude, and OpenCode prompts. Other providers stay observers.")
        }
        SettingsSection("Privacy") {
            Toggle("Hide activity details", isOn: $privacy)
                .settingsDetail("The notch shows only provider, project, and state; notifications only provider and state.")
        }
        SettingsSection("Local History") {
            LabeledContent("Keep finished sessions") {
                Picker("Keep finished sessions", selection: $retentionDays) {
                    Text("3 days").tag(3)
                    Text("7 days").tag(7)
                    Text("14 days").tag(14)
                    Text("30 days").tag(30)
                    Text("Forever").tag(0)
                }
            }
            HStack {
                Button("Open Activity Center") { runtime.openActivityCenter() }.buttonStyle(.pill)
                Button("Clear History…", role: .destructive) { confirmsClear = true }
                    .buttonStyle(.destructive)
                    .disabled(!runtime.store.sessions.contains { !$0.isActive })
            }
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLoginService.setEnabled(enabled)
            message = nil
        } catch {
            message = error.localizedDescription
        }
        launchAtLogin = LaunchAtLoginService.isEnabled
    }
}

/// A titled group of controls. Toggles render as trailing switches, pickers as trailing menus.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel(title: title)
            content
        }
        .font(Fonts.label)
        .toggleStyle(TrailingSwitch())
        .labeledContentStyle(TrailingControl())
        .pickerStyle(.menu)
        .tint(Palette.active)
    }
}

private struct TrailingSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.dimmedWhenDisabled().frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: configuration.$isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }
}

/// A title with its menu or value trailing, like the switches.
private struct TrailingControl: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.dimmedWhenDisabled().frame(maxWidth: .infinity, alignment: .leading)
            configuration.content.labelsHidden().fixedSize()
        }
    }
}

/// Fades text the way native controls fade when disabled; palette colours otherwise stay full strength.
private struct DimmedWhenDisabled: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.5)
    }
}

private extension View {
    func dimmedWhenDisabled() -> some View { modifier(DimmedWhenDisabled()) }
}

/// Status of the bundled updater, with the one action that moves it forward.
private struct UpdateSection: View {
    let updates: UpdateService
    @AppStorage(AppPreferences.Key.automaticallyCheckForUpdates) private var autoCheck = true
    @AppStorage(AppPreferences.Key.automaticallyInstallUpdates) private var autoInstall = false

    var body: some View {
        SettingsSection("Updates") {
            if case let .unavailable(reason) = updates.state {
                version(reason) { link("View Downloads", updates.releasePage) }
            } else {
                Toggle("Check automatically", isOn: $autoCheck)
                Toggle("Install automatically", isOn: $autoInstall)
                    .settingsDetail("Download updates and relaunch Agent Notch when they're ready.")
                    .disabled(!autoCheck)
                LabeledContent("Release channel") {
                    Picker("Release channel", selection: Binding(
                        get: { updates.channel },
                        set: { updates.selectChannel($0) }
                    )) {
                        ForEach(UpdateChannel.allCases) { Text($0.title).tag($0) }
                    }
                }
                .settingsDetail(updates.isPreview
                    ? "Unsigned preview builds. Nightly tracks main and may be unstable."
                    : "Nightly builds track main and may be unstable.")
                version(detail) { action }
            }
        }
        .onChange(of: autoCheck) { updates.preferencesChanged() }
        .onChange(of: autoInstall) { updates.preferencesChanged() }
    }

    private var detail: String? {
        switch updates.state {
        case .aheadOfStable: "This build is newer than the latest stable release. Your next update will be from Stable."
        case let .failed(message): message
        default: nil
        }
    }

    @ViewBuilder private var action: some View {
        switch updates.state {
        case .idle, .unavailable: Button("Check for Updates") { updates.check() }.buttonStyle(.pill)
        case .failed: Button("Retry") { updates.check() }.buttonStyle(.pill)
        case .checking: ProgressView().controlSize(.small)
        case .upToDate: Label("Up to date", systemImage: "checkmark.circle.fill").foregroundStyle(Palette.success)
        case .aheadOfStable: link("Download latest stable", updates.stableReleasePage)
        case let .available(version, notes, _):
            UpdateButton(version: version, notes: notes, install: updates.download)
                .id(version)
        case let .downloading(_, progress): ProgressView(value: progress).frame(width: 72).controlSize(.small)
        case .ready: Button("Restart to Update") { updates.install() }.buttonStyle(.prominent)
        case .installing: ProgressView().controlSize(.small)
        }
    }

    private func version(_ detail: String?, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text("Version \(updates.currentVersion)").settingsDetail(detail).frame(maxWidth: .infinity, alignment: .leading)
            control().font(Fonts.control)
        }
    }

    @ViewBuilder private func link(_ title: String, _ url: URL?) -> some View {
        if let url { Link(title, destination: url).buttonStyle(.pill) }
    }
}

/// Server and history problems, shown on top of Setup and Settings. Nothing while healthy.
struct HealthMessages: View {
    let runtime: AppRuntime

    var body: some View {
        if let error = runtime.serverError {
            Notice(text: "Local event relay unavailable: \(error)", symbol: "network.slash", color: Palette.failure)
        }
        if let notice = runtime.historyNotice {
            Notice(text: notice, symbol: "externaldrive.badge.checkmark", color: Palette.attention)
        }
    }
}

struct Notice: View {
    let text: String
    let symbol: String
    let color: Color

    var body: some View {
        Label(text, systemImage: symbol)
            .font(Fonts.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

extension View {
    /// Adds a muted explanation under a control's title.
    func settingsDetail(_ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            self
            if let detail {
                Text(detail).font(Fonts.caption).foregroundStyle(Palette.secondaryText).fixedSize(horizontal: false, vertical: true)
                    .dimmedWhenDisabled()
            }
        }
    }
}
