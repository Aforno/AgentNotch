import Carbon.HIToolbox

/// The optional system-wide hotkey that opens Activity Center.
enum GlobalShortcutChoice: String, CaseIterable, Identifiable {
    case off, controlOptionA, controlOptionN

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .controlOptionA: "Control-Option-A"
        case .controlOptionN: "Control-Option-N"
        }
    }

    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: AppPreferences.Key.globalActivityShortcut) ?? "") ?? .off
    }
}

/// Carbon is still the smallest permission-free way to register a global hotkey.
@MainActor
final class GlobalShortcut {
    private var hotKey: EventHotKeyRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { shortcut.action() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        register(.current)
    }

    func register(_ choice: GlobalShortcutChoice) {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        let key = switch choice {
        case .off: nil as Int?
        case .controlOptionA: kVK_ANSI_A
        case .controlOptionN: kVK_ANSI_N
        }
        guard let key else { return }
        RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x414E_4F54, id: 1),
                            GetApplicationEventTarget(), 0, &hotKey)
    }
}
