import AppKit
import SwiftUI

/// The borderless panel pinned over the notch. SwiftUI animates the island;
/// AppKit only snaps the panel to the size SwiftUI reports.
@MainActor
final class NotchPanelController: NSWindowController {
    private let runtime: AppRuntime
    private var geometry = DisplayGeometry.fallback

    init(runtime: AppRuntime) {
        self.runtime = runtime
        let panel = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.backgroundColor = .clear
        // The notch is always black, so its text and icons stay light in light mode too.
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        super.init(window: panel)
        // The panel lives as long as the app, so these never need removing.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        // Following the pointer between displays needs to see it move.
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, DisplayPreference.current == .pointer,
                      !self.geometry.screenFrame.contains(NSEvent.mouseLocation) else { return }
                self.refresh()
            }
        }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    var isSurfaceEnabled: Bool {
        UserDefaults.standard.bool(forKey: AppPreferences.Key.notchEnabled)
            && (geometry.hasPhysicalNotch || UserDefaults.standard.bool(forKey: AppPreferences.Key.showVirtualNotch))
    }

    func show() {
        guard isSurfaceEnabled else { return }
        window?.orderFrontRegardless()
    }

    /// Re-reads the display and preferences; rebuilds the island when the display changed.
    func refresh() {
        let updated = DisplayResolver.preferredScreen().map(DisplayGeometry.detect) ?? .fallback
        if updated != geometry || window?.contentView == nil {
            geometry = updated
            let host = NSHostingView(rootView: NotchRootView(runtime: runtime, geometry: geometry) { [weak self] size in
                // Resize outside SwiftUI's layout pass; resizing inside it re-enters NSHostingView.
                DispatchQueue.main.async { self?.resize(to: size) }
            })
            host.safeAreaRegions = []
            host.sizingOptions = []
            window?.contentView = host
            resize(to: CGSize(width: geometry.notchWidth, height: geometry.notchHeight))
        }
        runtime.surfaceHidden = !isSurfaceEnabled
        if isSurfaceEnabled { window?.orderFrontRegardless() } else { window?.orderOut(nil) }
    }

    private func resize(to size: CGSize) {
        let size = CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
        let frame = CGRect(x: geometry.screenFrame.midX - size.width / 2, y: geometry.screenFrame.maxY - size.height,
                           width: size.width, height: size.height)
        guard window?.frame != frame else { return }
        window?.setFrame(frame, display: false)
    }
}

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
