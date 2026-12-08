import AppKit
import SwiftUI

/// A black, dark-chrome app window hosting one SwiftUI root. Its frame is
/// remembered across launches under `frameName`.
@MainActor
final class NotchAppWindowController: NSWindowController, NSWindowDelegate {
    var onClose: () -> Void = {}

    init(title: String, frameName: String, size: CGSize, @ViewBuilder content: () -> some View) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.backgroundColor = .black
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = CGSize(width: size.width * 0.8, height: size.height * 0.8)
        window.contentView = NSHostingView(rootView: content())
        if !window.setFrameUsingName(frameName) { window.center() }
        window.setFrameAutosaveName(frameName)
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    /// Brings the window in front of the app the user is in. Agent Notch is an
    /// accessory app opened from a nonactivating panel or a global shortcut, so
    /// the cooperative `NSApp.activate()` is often declined and the window would
    /// open behind the frontmost app. The deprecated call still forces activation.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    func windowWillClose(_: Notification) { onClose() }
}
