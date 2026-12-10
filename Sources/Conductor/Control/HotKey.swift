import Carbon.HIToolbox
import AppKit

/// One global hotkey through Carbon's RegisterEventHotKey. Unlike an NSEvent global monitor this
/// fires even while another app has focus and swallows the keystroke, so it doesn't type anything.
final class HotKey {
    private static let signature: OSType = 0x434E4454 // "CNDT"
    private let id: UInt32
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    /// True if Carbon accepted the registration without conflict.
    private(set) var isRegistered = false
    /// Human-readable reason when registration failed (e.g. another app owns the shortcut).
    private(set) var registrationError: String?

    /// Default binding: control + option + command + H.
    static let defaultShortcut = Shortcut(
        keyCode: UInt16(kVK_ANSI_H),
        modifiers: CGEventFlags([.maskControl, .maskAlternate, .maskCommand]).rawValue
    )

    private static let functionKeyCodes: Set<UInt16> = [
        UInt16(kVK_F1), UInt16(kVK_F2), UInt16(kVK_F3), UInt16(kVK_F4),
        UInt16(kVK_F5), UInt16(kVK_F6), UInt16(kVK_F7), UInt16(kVK_F8),
        UInt16(kVK_F9), UInt16(kVK_F10), UInt16(kVK_F11), UInt16(kVK_F12),
    ]

    /// Global hotkeys swallow every matching press system-wide, so a bare typing key (like plain A,
    /// which also has keyCode 0 == GestureAction.unsetKey) is rejected. Require either a modifier
    /// (Command, Control, or Option) or a dedicated function key F1–F12.
    static func isValidGlobalShortcut(_ shortcut: Shortcut) -> Bool {
        if functionKeyCodes.contains(shortcut.keyCode) { return true }
        let required: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
        return !shortcut.flags.intersection(required).isEmpty
    }

    convenience init(shortcut: Shortcut = HotKey.defaultShortcut, id: UInt32 = 1, action: @escaping () -> Void) {
        if !Self.isValidGlobalShortcut(shortcut) {
            self.init(invalidReason: "Global shortcuts need ⌘, ⌃, ⌥, or a function key (F1–F12).", id: id, action: action)
            return
        }
        self.init(keyCode: UInt32(shortcut.keyCode),
                  modifiers: Self.carbonModifiers(from: shortcut.flags),
                  id: id,
                  action: action)
    }

    private init(invalidReason: String, id: UInt32, action: @escaping () -> Void) {
        self.id = id
        self.action = action
        self.isRegistered = false
        self.registrationError = invalidReason
    }

    init(keyCode: UInt32 = UInt32(kVK_ANSI_H),
         modifiers: UInt32 = UInt32(controlKey | optionKey | cmdKey),
         id: UInt32 = 1,
         action: @escaping () -> Void) {
        self.id = id
        self.action = action
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData, let event else { return noErr }
            var pressedID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &pressedID
            )
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            guard status == noErr, pressedID.signature == HotKey.signature, pressedID.id == hotKey.id else {
                return OSStatus(eventNotHandledErr)
            }
            hotKey.action()
            return noErr
        }, 1, &eventType, selfPointer, &handler)
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr {
            isRegistered = true
            registrationError = nil
        } else {
            isRegistered = false
            registrationError = "Shortcut couldn't be registered (error \(status)). Another app may already use it."
        }
    }

    static func carbonModifiers(from flags: CGEventFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.maskCommand) { result |= UInt32(cmdKey) }
        if flags.contains(.maskAlternate) { result |= UInt32(optionKey) }
        if flags.contains(.maskControl) { result |= UInt32(controlKey) }
        if flags.contains(.maskShift) { result |= UInt32(shiftKey) }
        return result
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}
