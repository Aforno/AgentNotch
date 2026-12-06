import AppKit
import SwiftUI

/// A black, dark-chrome app window hosting one SwiftUI root. Its frame is
/// remembered across launches under its title.
@MainActor
final class NotchAppWindowController: NSWindowController, NSWindowDelegate {
    var onClose: () -> Void = {}

    init(title: String, size: CGSize, @ViewBuilder content: () -> some View) {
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
        if !window.setFrameUsingName(title) { window.center() }
        window.setFrameAutosaveName(title)
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_: Notification) { onClose() }
}
