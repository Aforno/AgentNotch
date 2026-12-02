import AppKit

final class SettingsWindowController: NotchAppWindowController {
    private let presentation = SettingsPresentation()

    init(runtime: AppRuntime) {
        super.init(
            title: "Settings",
            identifier: "settings",
            size: NSSize(width: 580, height: 560),
            minSize: NSSize(width: 520, height: 480),
            frameAutosaveName: "AgentNotchSettings"
        )
        setContent(SettingsView(runtime: runtime, presentation: presentation))
    }

    func show(pane: SettingsPane?) {
        if let pane {
            presentation.pane = pane
        }
        show()
    }
}
