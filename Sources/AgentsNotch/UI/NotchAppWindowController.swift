import AppKit
import SwiftUI

/// A black, dark-chrome app window hosting one SwiftUI root. Settings,
/// Activity Center, and onboarding subclass it and call `setContent(_:)`.
@MainActor
class NotchAppWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let frameAutosaveName: String?

    /// Passing `minSize` makes the window resizable. `frameAutosaveName`
    /// remembers its frame across launches.
    init(
        title: String,
        identifier: String,
        size: NSSize,
        minSize: NSSize? = nil,
        frameAutosaveName: String? = nil
    ) {
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if minSize != nil {
            styleMask.insert(.resizable)
        }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.isOpaque = true
        window.isReleasedWhenClosed = false
        if let minSize {
            window.minSize = minSize
        }
        self.frameAutosaveName = frameAutosaveName
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Installs the SwiftUI root, then restores the saved frame or centers.
    func setContent(_ content: some View) {
        guard let window else { return }
        window.contentView = NSHostingView(rootView: content)
        if let frameAutosaveName {
            let restored = window.setFrameUsingName(frameAutosaveName)
            window.setFrameAutosaveName(frameAutosaveName)
            if restored { return }
        }
        window.center()
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
}
