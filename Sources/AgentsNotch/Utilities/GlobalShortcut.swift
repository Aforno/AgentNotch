import Carbon.HIToolbox

/// Optional system-wide hotkeys for Activity Center and toggling the notch.
enum GlobalShortcutChoice: String, CaseIterable, Identifiable {
    case off, controlOptionA, controlOptionN, controlOptionSpace, commandShiftA

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .controlOptionA: "Control-Option-A"
        case .controlOptionN: "Control-Option-N"
        case .controlOptionSpace: "Control-Option-Space"
        case .commandShiftA: "Command-Shift-A"
        }
    }

    var binding: (key: Int, modifiers: Int)? {
        switch self {
        case .off: nil
        case .controlOptionA: (kVK_ANSI_A, controlKey | optionKey)
        case .controlOptionN: (kVK_ANSI_N, controlKey | optionKey)
        case .controlOptionSpace: (kVK_Space, controlKey | optionKey)
        case .commandShiftA: (kVK_ANSI_A, cmdKey | shiftKey)
        }
    }

    static func current(for key: String) -> Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .off
    }
}

/// Carbon is still the smallest permission-free way to register global hotkeys.
@MainActor
final class GlobalShortcut {
    enum Slot: UInt32, CaseIterable {
        case activityCenter = 1
        case notchToggle = 2
    }

    private var hotKeys: [Slot: (choice: GlobalShortcutChoice, ref: EventHotKeyRef)] = [:]
    private let onTrigger: (Slot) -> Void

    init(onTrigger: @escaping (Slot) -> Void) {
        self.onTrigger = onTrigger
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            guard status == noErr, let slot = Slot(rawValue: hotKeyID.id) else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { shortcut.onTrigger(slot) }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    /// Keep the working shortcut until Carbon accepts its replacement.
    func register(_ choice: GlobalShortcutChoice, for slot: Slot) -> Bool {
        guard let binding = choice.binding else {
            if let existing = hotKeys.removeValue(forKey: slot) { UnregisterEventHotKey(existing.ref) }
            return true
        }
        if hotKeys[slot]?.choice == choice { return true }
        guard !hotKeys.values.contains(where: { $0.choice == choice }) else { return false }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x414E_4F54, id: slot.rawValue)
        guard RegisterEventHotKey(UInt32(binding.key), UInt32(binding.modifiers), id, GetApplicationEventTarget(), 0, &ref) == noErr,
              let ref else { return false }
        if let existing = hotKeys[slot] { UnregisterEventHotKey(existing.ref) }
        hotKeys[slot] = (choice, ref)
        return true
    }
}
