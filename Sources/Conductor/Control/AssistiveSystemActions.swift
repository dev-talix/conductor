import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Runs system-level assistive actions (Dictation, Accessibility Keyboard / Keyboard Viewer,
/// Mission Control) without stealing keyboard focus from the user's frontmost app or blocking
/// camera/input queues.
enum AssistiveSystemActions {
    private static let queue = DispatchQueue(label: "com.talix.conductor.assistive", qos: .userInitiated)
    private static let axTimeout: Float = 0.06
    /// macOS symbolic hotkey ID for Start/Stop Dictation.
    static let dictationSymbolicHotKeyID = "164"

    /// Opens macOS Mission Control directly via the system app bundle, falling back to Ctrl+Up.
    static func triggerMissionControl(fallbackKeyPress: @escaping @Sendable (CGKeyCode, CGEventFlags) -> Void) {
        let appURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        if FileManager.default.fileExists(atPath: appURL.path) {
            DispatchQueue.main.async {
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                    if error != nil {
                        fallbackKeyPress(CGKeyCode(kVK_UpArrow), .maskControl)
                    }
                }
            }
        } else {
            fallbackKeyPress(CGKeyCode(kVK_UpArrow), .maskControl)
        }
    }

    /// Triggers macOS Dictation in the frontmost application: first by invoking its Edit -> Start/Stop
    /// Dictation menu item via Accessibility (off-thread, bounded timeout), then falling back to the
    /// user's configured macOS Dictation symbolic hotkey (ID 164). Rechecks `canStillDeliver` on the
    /// main actor before sending any delayed fallback shortcut so stopping or switching apps mid-lookup
    /// never fires Dictation into the wrong context.
    static func triggerDictation(
        frontmostPID: pid_t?,
        canStillDeliver: @escaping @MainActor () -> Bool,
        sendShortcut: @escaping @Sendable (Shortcut) -> Void,
        onUnavailable: @escaping @MainActor (String) -> Void
    ) {
        queue.async {
            if let pid = frontmostPID, pressDictationMenuItem(pid: pid) {
                return
            }
            let shortcut = configuredDictationShortcut()
            DispatchQueue.main.async {
                guard canStillDeliver() else { return }
                if let shortcut {
                    sendShortcut(shortcut)
                } else {
                    onUnavailable("Turn on Dictation in System Settings > Keyboard, or bind a dictation shortcut with Hold a key.")
                }
            }
        }
    }

    /// Opens macOS's on-screen Keyboard Viewer when already enabled as an input source, or launches
    /// the Accessibility Keyboard / System Settings pane without mutating the user's input sources.
    @MainActor
    static func openAccessibilityKeyboard() {
        // 1. Only select Keyboard Viewer if the user already has it enabled in Input Sources.
        let filter = [kTISPropertyInputSourceID as String: "com.apple.KeyboardViewer"] as CFDictionary
        if let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
           let viewer = list.first,
           TISSelectInputSource(viewer) == noErr {
            return
        }
        // 2. If macOS Accessibility Keyboard is turned on, launch/surface Assistive Control.
        let assistiveURL = URL(fileURLWithPath: "/System/Library/Input Methods/Assistive Control.app")
        let virtualKeyboardEnabled = UserDefaults(suiteName: "com.apple.universalaccess")?.bool(forKey: "virtualKeyboardOnOff") ?? false
        if virtualKeyboardEnabled, FileManager.default.fileExists(atPath: assistiveURL.path) {
            NSWorkspace.shared.openApplication(at: assistiveURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        // 3. Otherwise take the user straight to Accessibility Keyboard settings.
        if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Seeing_Keyboard") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Parses an entry from `com.apple.symbolichotkeys` `AppleSymbolicHotKeys` into a `Shortcut`.
    /// Pure helper for deterministic unit tests.
    static func parseSymbolicHotKey(_ entry: [String: Any]) -> Shortcut? {
        guard entry["enabled"] as? Bool == true,
              let value = entry["value"] as? [String: Any],
              let params = value["parameters"] as? [Int],
              params.count >= 3 else { return nil }
        let keyCode = params[1]
        let rawModifiers = params[2]
        // 65535 (0xFFFF) means "no keycode / double-tap Fn" which cannot be posted as one keyPress.
        guard keyCode >= 0, keyCode < 128 else { return nil }
        var flags: CGEventFlags = []
        if (rawModifiers & Int(NSEvent.ModifierFlags.command.rawValue)) != 0 { flags.insert(.maskCommand) }
        if (rawModifiers & Int(NSEvent.ModifierFlags.option.rawValue)) != 0 { flags.insert(.maskAlternate) }
        if (rawModifiers & Int(NSEvent.ModifierFlags.control.rawValue)) != 0 { flags.insert(.maskControl) }
        if (rawModifiers & Int(NSEvent.ModifierFlags.shift.rawValue)) != 0 { flags.insert(.maskShift) }
        return Shortcut(keyCode: UInt16(keyCode), modifiers: flags.rawValue)
    }

    private static func configuredDictationShortcut() -> Shortcut? {
        guard let hotKeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys"),
              let entry = hotKeys[dictationSymbolicHotKeyID] as? [String: Any] else { return nil }
        return parseSymbolicHotKey(entry)
    }

    private static func pressDictationMenuItem(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeout)
        var barRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &barRef) == .success,
              let barVal = barRef, CFGetTypeID(barVal) == AXUIElementGetTypeID() else { return false }
        let menuBar = barVal as! AXUIElement
        AXUIElementSetMessagingTimeout(menuBar, axTimeout)

        var itemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &itemsRef) == .success,
              let barItems = itemsRef as? [AXUIElement] else { return false }

        // Read each top-level menu title at most once, putting Edit first without AX calls inside a sort.
        var editItems: [AXUIElement] = []
        var otherItems: [AXUIElement] = []
        for barItem in barItems.prefix(8) {
            AXUIElementSetMessagingTimeout(barItem, axTimeout)
            if (titleOf(barItem) ?? "").lowercased() == "edit" {
                editItems.append(barItem)
            } else {
                otherItems.append(barItem)
            }
        }
        for barItem in (editItems + otherItems).prefix(6) {
            AXUIElementSetMessagingTimeout(barItem, axTimeout)
            var submenuChildrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(barItem, kAXChildrenAttribute as CFString, &submenuChildrenRef) == .success,
                  let submenus = submenuChildrenRef as? [AXUIElement],
                  let menu = submenus.first else { continue }
            AXUIElementSetMessagingTimeout(menu, axTimeout)
            var menuItemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &menuItemsRef) == .success,
                  let menuItems = menuItemsRef as? [AXUIElement] else { continue }
            for item in menuItems {
                AXUIElementSetMessagingTimeout(item, axTimeout)
                guard let title = titleOf(item)?.lowercased(),
                      title.contains("dictation") else { continue }
                var enabledRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                   let enabled = enabledRef as? Bool, !enabled {
                    continue
                }
                if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    private static func titleOf(_ element: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }
}
