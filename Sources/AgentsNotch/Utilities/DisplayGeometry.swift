import AppKit
import Observation

@Observable
@MainActor
final class DisplayModel {
    var geometry: DisplayGeometry

    init(_ geometry: DisplayGeometry = .fallback) {
        self.geometry = geometry
    }
}

struct DisplayGeometry: Equatable {
    let screenFrame: CGRect
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let hasPhysicalNotch: Bool

    /// Placeholder for the rare no-screen window (clamshell boot, screenless
    /// launch). The display-change observer replaces it as soon as a screen
    /// appears, so only rough proportions matter here.
    static let fallback = DisplayGeometry(
        screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        notchWidth: 176,
        notchHeight: 30,
        hasPhysicalNotch: false
    )

    static func detect(on screen: NSScreen) -> DisplayGeometry {
        let leftArea = screen.auxiliaryTopLeftArea
        let rightArea = screen.auxiliaryTopRightArea
        let safeTop = screen.safeAreaInsets.top

        let detectedWidth: CGFloat?
        if let leftArea, let rightArea, rightArea.minX > leftArea.maxX {
            detectedWidth = rightArea.minX - leftArea.maxX
        } else {
            detectedWidth = nil
        }

        let hasNotch = safeTop > 0 && detectedWidth != nil
        let notchWidth = hasNotch ? max(detectedWidth ?? 0, 120) : 176
        let notchHeight = hasNotch ? max(safeTop, 28) : 30

        return DisplayGeometry(
            screenFrame: screen.frame,
            notchWidth: notchWidth,
            notchHeight: notchHeight,
            hasPhysicalNotch: hasNotch
        )
    }
}

enum DisplayPreference: String, CaseIterable, Identifiable {
    case primary
    case notch
    case pointer

    var id: String { rawValue }

    static var current: Self {
        current(in: .standard)
    }

    static func current(in defaults: UserDefaults) -> Self {
        Self(rawValue: defaults.string(forKey: AppPreferences.Key.displayPreference) ?? "") ?? .primary
    }

    var title: String {
        switch self {
        case .primary: "Primary display"
        case .notch: "Display with notch"
        case .pointer: "Display under pointer"
        }
    }
}

enum DisplayResolver {
    static func preferredScreen(
        for preference: DisplayPreference = .current,
        screens: [NSScreen] = NSScreen.screens,
        mouseLocation: NSPoint = NSEvent.mouseLocation
    ) -> NSScreen? {
        switch preference {
        case .pointer:
            return screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        case .notch:
            return screens.first { DisplayGeometry.detect(on: $0).hasPhysicalNotch }
                ?? screens.first
                ?? NSScreen.main
        case .primary:
            return screens.first ?? NSScreen.main
        }
    }
}
