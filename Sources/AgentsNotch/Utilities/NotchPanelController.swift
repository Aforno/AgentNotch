import AppKit
import QuartzCore
import SwiftUI

/// The borderless panel pinned over the notch. SwiftUI animates the island;
/// AppKit only snaps the panel to the size SwiftUI reports.
@MainActor
final class NotchPanelController: NSWindowController {
    private let runtime: AppRuntime
    private let defaults: UserDefaults
    private let screenCountProvider: () -> Int
    private let hasAnyPhysicalNotchProvider: () -> Bool
    private let geometryProvider: (DisplayPreference) -> DisplayGeometry
    private let mouseLocationProvider: () -> NSPoint
    private let clockProvider: () -> TimeInterval
    private let display = DisplayModel()
    private var hostingView: NSHostingView<NotchRootView>?
    private var currentSize = CGSize(width: DisplayGeometry.fallback.notchWidth, height: DisplayGeometry.fallback.notchHeight)

    private(set) var cachedDisplayPreference: DisplayPreference
    private var cachedNotchEnabled: Bool
    private var cachedShowVirtualNotch: Bool
    private var cachedHideInFullscreen: Bool

    // Owned on @MainActor; read in deinit to deregister the global mouse monitor.
    private nonisolated(unsafe) var globalMouseMonitor: Any?
    // Owned on @MainActor; read in deinit to deregister the local mouse monitor.
    private nonisolated(unsafe) var localMouseMonitor: Any?
    // Owned on @MainActor; read in deinit to remove NotificationCenter observers.
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []

    private var lastPointerCheckTime: TimeInterval?
    // Owned on @MainActor; cancelled in deinit so no trailing check outlives the controller.
    private nonisolated(unsafe) var trailingPointerTask: Task<Void, Never>?
    static let pointerCheckInterval: TimeInterval = 0.05

    private var geometry: DisplayGeometry { display.geometry }

    init(
        runtime: AppRuntime,
        defaults: UserDefaults = .standard,
        screenCountProvider: @escaping () -> Int = { NSScreen.screens.count },
        hasAnyPhysicalNotchProvider: @escaping () -> Bool = {
            NSScreen.screens.contains { DisplayGeometry.detect(on: $0).hasPhysicalNotch }
        },
        geometryProvider: @escaping (DisplayPreference) -> DisplayGeometry = { preference in
            DisplayResolver.preferredScreen(for: preference).map(DisplayGeometry.detect) ?? .fallback
        },
        mouseLocationProvider: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        clockProvider: @escaping () -> TimeInterval = { CACurrentMediaTime() }
    ) {
        self.runtime = runtime
        self.defaults = defaults
        self.screenCountProvider = screenCountProvider
        self.hasAnyPhysicalNotchProvider = hasAnyPhysicalNotchProvider
        self.geometryProvider = geometryProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.clockProvider = clockProvider
        cachedDisplayPreference = DisplayPreference.current(in: defaults)
        cachedNotchEnabled = defaults.bool(forKey: AppPreferences.Key.notchEnabled)
        cachedShowVirtualNotch = defaults.bool(forKey: AppPreferences.Key.showVirtualNotch)
        cachedHideInFullscreen = defaults.bool(forKey: AppPreferences.Key.hideInFullscreen)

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
        panel.collectionBehavior = Self.collectionBehavior(hideInFullscreen: cachedHideInFullscreen)
        super.init(window: panel)

        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        let defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.preferencesDidChange() } }
        notificationObservers = [screenObserver, defaultsObserver]

        refresh()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    deinit {
        trailingPointerTask?.cancel()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        let monitors = [globalMouseMonitor, localMouseMonitor].compactMap { $0 }
        guard !monitors.isEmpty else { return }
        if Thread.isMainThread {
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
        } else {
            let box = UncheckedMonitorBox(monitors: monitors)
            DispatchQueue.main.async {
                for monitor in box.monitors { NSEvent.removeMonitor(monitor) }
            }
        }
    }

    var isSurfaceEnabled: Bool {
        cachedNotchEnabled && (geometry.hasPhysicalNotch || cachedShowVirtualNotch)
    }

    var hasPointerMonitors: Bool {
        globalMouseMonitor != nil || localMouseMonitor != nil
    }

    var hasHostingView: Bool {
        hostingView != nil
    }

    /// Monitors pointer movement whenever the notch could appear on at least one display,
    /// so moving onto a non-notched external display does not permanently lose the monitors.
    static func shouldMonitorPointer(
        notchEnabled: Bool, showVirtualNotch: Bool = true, hasAnyPhysicalNotch: Bool = true,
        displayPreference: DisplayPreference, screenCount: Int
    ) -> Bool {
        notchEnabled && (showVirtualNotch || hasAnyPhysicalNotch) && displayPreference == .pointer && screenCount > 1
    }

    func show() {
        guard isSurfaceEnabled else { return }
        window?.orderFrontRegardless()
    }

    private func reloadPreferences() -> Bool {
        let displayPreference = DisplayPreference.current(in: defaults)
        let notchEnabled = defaults.bool(forKey: AppPreferences.Key.notchEnabled)
        let showVirtualNotch = defaults.bool(forKey: AppPreferences.Key.showVirtualNotch)
        let hideInFullscreen = defaults.bool(forKey: AppPreferences.Key.hideInFullscreen)
        let changed = displayPreference != cachedDisplayPreference
            || notchEnabled != cachedNotchEnabled
            || showVirtualNotch != cachedShowVirtualNotch
            || hideInFullscreen != cachedHideInFullscreen
        cachedDisplayPreference = displayPreference
        cachedNotchEnabled = notchEnabled
        cachedShowVirtualNotch = showVirtualNotch
        cachedHideInFullscreen = hideInFullscreen
        return changed
    }

    private func preferencesDidChange() {
        guard reloadPreferences() else { return }
        refresh()
    }

    /// Checks whether the pointer left the active display, coalescing high-rate mouse moves
    /// so rapid pointer bursts never spam screen lookups while still catching fast monitor switches.
    func handlePointerMoved() {
        guard cachedDisplayPreference == .pointer else { return }
        let now = clockProvider()
        if let lastCheck = lastPointerCheckTime {
            let elapsed = now - lastCheck
            if elapsed < Self.pointerCheckInterval {
                scheduleTrailingPointerCheck(after: Self.pointerCheckInterval - elapsed)
                return
            }
        }
        trailingPointerTask?.cancel()
        trailingPointerTask = nil
        lastPointerCheckTime = now
        followPointerNow()
    }

    private func scheduleTrailingPointerCheck(after delay: TimeInterval) {
        guard trailingPointerTask == nil else { return }
        let wait = max(0.001, delay)
        trailingPointerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.trailingPointerTask = nil
            guard self.cachedDisplayPreference == .pointer else { return }
            self.lastPointerCheckTime = self.clockProvider()
            self.followPointerNow()
        }
    }

    private func followPointerNow() {
        guard cachedDisplayPreference == .pointer, !geometry.screenFrame.contains(mouseLocationProvider()) else { return }
        refresh()
    }

    private func updatePointerMonitors(hasPhysicalNotch: Bool) {
        let shouldMonitor = Self.shouldMonitorPointer(
            notchEnabled: cachedNotchEnabled,
            showVirtualNotch: cachedShowVirtualNotch,
            hasAnyPhysicalNotch: hasPhysicalNotch,
            displayPreference: cachedDisplayPreference,
            screenCount: screenCountProvider()
        )
        if shouldMonitor {
            guard globalMouseMonitor == nil, localMouseMonitor == nil else { return }
            // The global monitor does not see moves over our own windows.
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                MainActor.assumeIsolated { self?.handlePointerMoved() }
            }
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                MainActor.assumeIsolated { self?.handlePointerMoved() }
                return event
            }
        } else {
            trailingPointerTask?.cancel()
            trailingPointerTask = nil
            lastPointerCheckTime = nil
            if let globalMouseMonitor {
                NSEvent.removeMonitor(globalMouseMonitor)
                self.globalMouseMonitor = nil
            }
            if let localMouseMonitor {
                NSEvent.removeMonitor(localMouseMonitor)
                self.localMouseMonitor = nil
            }
        }
    }

    /// Re-reads the display and preferences; updates the shared display model
    /// in place so switching monitors preserves notch presentation state.
    func refresh() {
        _ = reloadPreferences()
        window?.collectionBehavior = Self.collectionBehavior(hideInFullscreen: cachedHideInFullscreen)
        let updated = geometryProvider(cachedDisplayPreference)
        let geometryChanged = updated != display.geometry
        if geometryChanged { display.geometry = updated }

        let enabled = isSurfaceEnabled
        let hasPhysicalNotch = updated.hasPhysicalNotch || hasAnyPhysicalNotchProvider()
        runtime.surfaceHidden = !enabled
        if enabled {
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
            window?.orderFrontRegardless()
        } else {
            window?.orderOut(nil)
            // A temporary move off the notched display must keep pinned details and draft answers.
            if !cachedNotchEnabled || !hasPhysicalNotch {
                window?.contentView = nil
                hostingView = nil
            }
        }
        updatePointerMonitors(hasPhysicalNotch: hasPhysicalNotch)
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

// Transfers opaque NSEvent monitor tokens to the main queue solely for NSEvent.removeMonitor.
private struct UncheckedMonitorBox: @unchecked Sendable {
    let monitors: [Any]
}

final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
