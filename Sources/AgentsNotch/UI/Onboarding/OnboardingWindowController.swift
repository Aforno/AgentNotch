import AppKit

final class OnboardingWindowController: NotchAppWindowController {
    init(runtime: AppRuntime) {
        super.init(
            title: "Welcome to Agent Notch",
            identifier: "onboarding",
            size: NSSize(width: 640, height: 560)
        )
        setContent(OnboardingView(runtime: runtime, onDone: { [weak self] in self?.close() }))
    }
}
