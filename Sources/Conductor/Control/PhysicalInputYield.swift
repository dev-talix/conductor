import AppKit
import CoreGraphics
import Foundation

/// Pure-logic state for auto-yielding hand control when the user touches a physical mouse,
/// trackpad, or keyboard so Conductor never fights direct hardware input.
struct PhysicalInputYieldState: Equatable {
    enum Kind: Equatable {
        case pointer
        case keyboard
    }

    var enabled = true
    var yieldOnKeyboard = true
    var gracePeriod: TimeInterval = 2.5
    private(set) var yieldedUntil: TimeInterval = -.infinity

    /// Records a real hardware input event. Returns true if the event triggered or extended yield.
    @discardableResult
    mutating func record(_ kind: Kind, at now: TimeInterval) -> Bool {
        guard enabled else { return false }
        if kind == .keyboard, !yieldOnKeyboard { return false }
        let until = now + max(0, gracePeriod)
        yieldedUntil = max(yieldedUntil, until)
        return true
    }

    func isYielding(at now: TimeInterval) -> Bool {
        enabled && now < yieldedUntil
    }

    mutating func reset() {
        yieldedUntil = -.infinity
    }
}

/// Passively watches hardware mouse, trackpad, scroll, and key events via NSEvent's global monitor
/// (avoiding CGEventTap and an extra Input Monitoring prompt for pointer events), filtering out
/// Conductor's own synthetic CGEvents by `InputController.syntheticEventTag`.
@MainActor
final class PhysicalInputMonitor {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private let onInput: (PhysicalInputYieldState.Kind) -> Void

    init(onInput: @escaping (PhysicalInputYieldState.Kind) -> Void) {
        self.onInput = onInput
    }

    func start() {
        guard globalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .scrollWheel, .keyDown,
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func handle(_ event: NSEvent) {
        guard !Self.isSynthetic(event.cgEvent) else { return }
        let kind: PhysicalInputYieldState.Kind = event.type == .keyDown ? .keyboard : .pointer
        onInput(kind)
    }

    /// True if `cgEvent` carries Conductor's synthetic event tag or was injected by another user
    /// process (such as a dictation app pasting text via synthetic ⌘V) rather than kernel HID hardware.
    nonisolated static func isSynthetic(_ cgEvent: CGEvent?) -> Bool {
        guard let cgEvent else { return false }
        if cgEvent.getIntegerValueField(.eventSourceUserData) == InputController.syntheticEventTag {
            return true
        }
        return cgEvent.getIntegerValueField(.eventSourceUnixProcessID) != 0
    }

    deinit {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    }
}
