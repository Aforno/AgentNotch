import AppKit

final class ActivityCenterWindowController: NotchAppWindowController {
    init(runtime: AppRuntime) {
        super.init(
            title: "Activity Center",
            identifier: "activity-center",
            size: NSSize(width: 940, height: 620),
            minSize: NSSize(width: 760, height: 500),
            frameAutosaveName: "AgentNotchActivityCenter"
        )
        setContent(ActivityCenterView(runtime: runtime))
    }
}
