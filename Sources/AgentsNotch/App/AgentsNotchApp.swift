import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let runtime = AppRuntime()
    private var panel: NotchPanelController?
    private var windows: [String: NotchAppWindowController] = [:]
    private static let activateNotification = Notification.Name("com.afonsoferreira.AgentNotch.activate")

    func applicationDidFinishLaunching(_: Notification) {
        // One instance owns the socket: a second launch wakes the first and quits.
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let current = NSRunningApplication.current
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: {
            $0 != current && ($0.launchDate ?? .distantPast) < (current.launchDate ?? .distantFuture)
        }) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.activateNotification, object: String(existing.processIdentifier), deliverImmediately: true
            )
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Self.activateNotification, object: String(current.processIdentifier), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.runtime.openActivityCenter() }
        }

        AppPreferences.registerDefaults()
        NSApp.setActivationPolicy(.accessory)
        runtime.route = { [weak self] in self?.show($0) }
        let panel = NotchPanelController(runtime: runtime)
        self.panel = panel
        runtime.panel = panel
        runtime.shortcuts = GlobalShortcut { [weak self] slot in
            switch slot {
            case .activityCenter: self?.runtime.openActivityCenter()
            case .notchToggle: self?.runtime.toggleNotch()
            }
        }
        runtime.setShortcut(.current(for: AppPreferences.Key.globalActivityShortcut), for: .activityCenter)
        runtime.setShortcut(.current(for: AppPreferences.Key.globalNotchShortcut), for: .notchToggle)
        panel.show()
        runtime.start()
        if !UserDefaults.standard.bool(forKey: AppPreferences.Key.hasCompletedOnboarding) {
            show(.onboarding)
        }
    }

    func applicationWillTerminate(_: Notification) {
        runtime.stop()
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        runtime.openActivityCenter()
        return true
    }

    private func show(_ route: Route) {
        let (key, title, size): (String, String, CGSize) = switch route {
        case .activityCenter: ("ActivityCenter", "Activity Center", CGSize(width: 980, height: 640))
        case .settings: ("Settings", "Settings", CGSize(width: 620, height: 560))
        case .onboarding: ("Onboarding", "Welcome to Agent Notch", CGSize(width: 560, height: 620))
        }
        // Frame names keep the window sizes saved by earlier releases.
        let window = windows[key] ?? NotchAppWindowController(title: title, frameName: "AgentNotch\(key)", size: size) {
            switch route {
            case let .activityCenter(search): ActivityCenterView(runtime: self.runtime, searchOnOpen: search)
            case .settings: SettingsView(runtime: self.runtime)
            case .onboarding: OnboardingView(runtime: self.runtime) { self.windows["Onboarding"]?.close() }
            }
        }
        window.onClose = { [weak self] in self?.windows[key] = nil }
        windows[key] = window
        window.show()
    }
}

@main
struct AgentsNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The notch can be hidden (disabled, or no notch and no virtual one);
        // the menu bar item is then the way back in.
        MenuBarExtra("Agent Notch", systemImage: "rectangle.badge.minus", isInserted: Binding(
            get: { delegate.runtime.surfaceHidden }, set: { _ in }
        )) {
            Button("Open Activity Center") { delegate.runtime.openActivityCenter() }
            Button("Settings…") { delegate.runtime.openSettings() }
            Button("Show Setup") { delegate.runtime.route(.onboarding) }
            Divider()
            Button("Quit Agent Notch") { NSApp.terminate(nil) }
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { delegate.runtime.openSettings() }.keyboardShortcut(",")
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.runtime.updates.check() }
            }
            CommandMenu("Agents") {
                Button("Open Activity Center") { delegate.runtime.openActivityCenter() }.keyboardShortcut("1")
                Button("Find Sessions…") { delegate.runtime.openActivityCenter(search: true) }.keyboardShortcut("f")
                Button("Show Setup") { delegate.runtime.route(.onboarding) }
            }
        }
    }
}
