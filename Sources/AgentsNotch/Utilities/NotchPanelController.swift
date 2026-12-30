import AppKit
import SwiftUI

/// The borderless panel pinned over the notch. SwiftUI animates the island;
/// AppKit only snaps the panel to the size SwiftUI reports.
@MainActor
final class NotchPanelController: NSWindowController {
    private let runtime: AppRuntime
    private let display = DisplayModel()
    private var hostingView: NSHostingView<NotchRootView>?
    private var currentSize = CGSize(width: DisplayGeometry.fallback.notchWidth, height: DisplayGeometry.fallback.notchHeight)

    private var geometry: DisplayGeometry { display.geometry }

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
        panel.collectionBehavior = Self.collectionBehavior(hideInFullscreen: UserDefaults.standard.bool(forKey: AppPreferences.Key.hideInFullscreen))
        super.init(window: panel)
        // The panel lives as long as the app, so these never need removing.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        // The global monitor does not see moves over our own windows.
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.followPointer() }
        }
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated { self?.followPointer() }
            return event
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

    private func followPointer() {
        guard DisplayPreference.current == .pointer, !geometry.screenFrame.contains(NSEvent.mouseLocation) else { return }
        refresh()
    }

    /// Re-reads the display and preferences; updates the shared display model
    /// in place so switching monitors preserves notch presentation state.
    func refresh() {
        let hideInFullscreen = UserDefaults.standard.bool(forKey: AppPreferences.Key.hideInFullscreen)
        window?.collectionBehavior = Self.collectionBehavior(hideInFullscreen: hideInFullscreen)
        let updated = DisplayResolver.preferredScreen().map(DisplayGeometry.detect) ?? .fallback
        let geometryChanged = updated != display.geometry
        if geometryChanged { display.geometry = updated }
        if hostingView == nil {
            let host = NSHostingView(rootView: NotchRootView(runtime: runtime, display: display) { [weak self] size in
                // Resize outside SwiftUI's layout pass; resizing inside it re-enters NSHostingView.
                DispatchQueue.main.async { self?.resize(to: size) }
            })
            host.safeAreaRegions = []
            host.sizingOptions = []
            hostingView = host
            window?.contentView = host
            resize(to: CGSize(width: updated.notchWidth, height: updated.notchHeight))
        } else if geometryChanged {
            resize(to: currentSize)
        }
        runtime.surfaceHidden = !isSurfaceEnabled
        if isSurfaceEnabled { window?.orderFrontRegardless() } else { window?.orderOut(nil) }
    }

    static func collectionBehavior(hideInFullscreen: Bool) -> NSWindow.CollectionBehavior {
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if !hideInFullscreen { behavior.insert(.fullScreenAuxiliary) }
        return behavior
    }

    private func resize(to size: CGSize) {
        let size = CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
        currentSize = size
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
