import CoreGraphics
import Carbon.HIToolbox

/// Posts synthetic input through CGEvent. All coordinates are global display points with a
/// top-left origin, which is what CGEvent uses (and not what AppKit uses).
final class InputController: InputSink, @unchecked Sendable {
    /// Unique tag written onto Conductor's CGEventSource (`"CNDT"`), so `PhysicalInputMonitor`
    /// ignores Conductor's own posted events and only yields on real hardware input.
    static let syntheticEventTag: Int64 = 0x434E4454

    private var position: CGPoint
    private var leftDown = false
    /// Keys held by "Hold a key" bindings, so they can always be let go.
    private var heldKeys: [UInt16: Shortcut] = [:]
    private let source: CGEventSource?
    private let liveLocation: () -> CGPoint?
    private let postEvent: (CGEvent) -> Void

    init(liveLocation: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location },
         postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
        self.liveLocation = liveLocation
        self.postEvent = postEvent
        let created = CGEventSource(stateID: .combinedSessionState)
        created?.userData = Self.syntheticEventTag
        source = created
        position = liveLocation() ?? .zero
    }

    var isLeftButtonDown: Bool { leftDown }
    /// Where the cursor was last put, and where the next button goes down.
    var location: CGPoint { position }

    /// Distance beyond which a live cursor query overrides cached `position`, distinguishing a
    /// physical mouse move from the sub-millisecond WindowServer readback lag right after a glide tick.
    static let liveSyncThreshold: CGFloat = 4

    func move(to point: CGPoint) {
        let reference = syncedReferencePosition()
        let dx = Int64((point.x - reference.x).rounded())
        let dy = Int64((point.y - reference.y).rounded())
        position = point
        let type: CGEventType = leftDown ? .leftMouseDragged : .mouseMoved
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event?.setIntegerValueField(.mouseEventDeltaY, value: dy)
        post(event)
    }

    private func syncedReferencePosition() -> CGPoint {
        if let live = liveLocation(), live.distance(to: position) > Self.liveSyncThreshold {
            position = live
        }
        return position
    }

    private func syncedClickPosition() -> CGPoint {
        syncedReferencePosition()
    }

    func leftDown(clickCount: Int = 1) {
        guard !leftDown else { return }
        let spot = syncedClickPosition()
        guard let event = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: spot, mouseButton: .left) else { return }
        leftDown = true
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        post(event)
    }

    func leftUp(clickCount: Int = 1) {
        guard leftDown else { return }
        let spot = syncedClickPosition()
        leftDown = false
        let event = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: spot, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        post(event)
    }

    func rightClick() {
        let spot = syncedClickPosition()
        post(CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: spot, mouseButton: .right))
        post(CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: spot, mouseButton: .right))
    }

    func middleClick() {
        let spot = syncedClickPosition()
        post(CGEvent(mouseEventSource: source, mouseType: .otherMouseDown, mouseCursorPosition: spot, mouseButton: .center))
        post(CGEvent(mouseEventSource: source, mouseType: .otherMouseUp, mouseCursorPosition: spot, mouseButton: .center))
    }

    /// Positive dy scrolls content up (same sign as a trackpad swipe up with natural scrolling).
    func scroll(dy: Int32, dx: Int32 = 0, flags: CGEventFlags = []) {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        event.flags = flags
        post(event)
    }

    func keyPress(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        post(down)
        post(up)
    }

    /// Presses a key and leaves it down until `keyUp`. Modifier keys go out as flagsChanged events
    /// with the left/right device bit set, which is how apps tell Right ⌘ from Left ⌘.
    func keyDown(_ key: Shortcut) {
        guard heldKeys[key.keyCode] == nil else { return }
        heldKeys[key.keyCode] = key
        post(Self.keyEvent(key, down: true, source: source))
    }

    func keyUp(_ key: Shortcut) {
        guard heldKeys.removeValue(forKey: key.keyCode) != nil else { return }
        post(Self.keyEvent(key, down: false, source: source))
    }

    /// Modifier flag and NX device bit for each modifier key code.
    static func modifier(for keyCode: UInt16) -> (flag: CGEventFlags, device: UInt64)? {
        switch keyCode {
        case 55: return (.maskCommand, 0x08)     // left command
        case 54: return (.maskCommand, 0x10)     // right command
        case 56: return (.maskShift, 0x02)
        case 60: return (.maskShift, 0x04)
        case 58: return (.maskAlternate, 0x20)
        case 61: return (.maskAlternate, 0x40)
        case 59: return (.maskControl, 0x01)
        case 62: return (.maskControl, 0x2000)
        case 63: return (.maskSecondaryFn, 0)
        default: return nil
        }
    }

    /// The flags a hold-key event carries: the binding's own modifiers, plus the key's own flag and
    /// device bit while a modifier key is down.
    static func flags(for key: Shortcut, down: Bool) -> CGEventFlags {
        var flags = key.flags
        if down, let modifier = modifier(for: key.keyCode) {
            flags.insert(modifier.flag)
            flags.insert(CGEventFlags(rawValue: modifier.device))
        }
        return flags
    }

    private static func keyEvent(_ key: Shortcut, down: Bool, source: CGEventSource?) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key.keyCode), keyDown: down)
        if modifier(for: key.keyCode) != nil { event?.type = .flagsChanged }
        event?.flags = flags(for: key, down: down)
        return event
    }

    /// Lets go of anything held and resyncs cached position with the live cursor. Called when the
    /// hand disappears, physical input yields control, or tracking pauses so a drag never sticks.
    func releaseAll() {
        if leftDown { leftUp() }
        for key in heldKeys.values { keyUp(key) }
        if let live = liveLocation() { position = live }
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        postEvent(event)
    }
}

enum KeyCodes {
    static let equals = CGKeyCode(kVK_ANSI_Equal)
    static let minus = CGKeyCode(kVK_ANSI_Minus)
}

/// The scheduler's only input boundary. Tests use a recording sink and never create CGEvents.
protocol InputSink: AnyObject {
    var location: CGPoint { get }
    func send(_ command: InputCommand)
}

extension InputController {
    func send(_ command: InputCommand) {
        switch command {
        case .move(let point): move(to: point)
        case .leftDown(let count): leftDown(clickCount: count)
        case .leftUp(let count): leftUp(clickCount: count)
        case .rightClick: rightClick()
        case .middleClick: middleClick()
        case .keyPress(let key, let flags): keyPress(key, flags: flags)
        case .keyDown(let key): keyDown(key)
        case .keyUp(let key): keyUp(key)
        case .scroll(let dy, let flags): scroll(dy: dy, flags: flags)
        case .cancelGlide: break
        case .releaseAll: releaseAll()
        }
    }
}
