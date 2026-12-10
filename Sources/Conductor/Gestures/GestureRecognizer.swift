import CoreGraphics
import Foundation

/// Turns a stream of hand poses into input actions through a user-editable GestureMap. Pure logic,
/// no camera or CGEvent, so the whole thing is unit tested with synthesized hands. Coordinates in
/// and out are normalized frame space.
///
/// Per-gesture state (pinch debounce, cross hysteresis, swipe trail, dwell stillness, ready hold,
/// two-finger debounce, scroll-mode neutral) lives in modular sub-trackers (`GestureTrackers.swift`)
/// so resets and mode transitions cannot leave stray state behind.
struct GestureRecognizer {
    enum Mode: String {
        case idle = "No hand"
        case waiting = "Hold an open hand still to take control"
        case paused = "Paused"
        case point = "Move"
        case drag = "Pinch"
        case scroll = "Scroll"
        case zoom = "Zoom"
        case swipe = "Two fingers: swipe left or right"
        case scrollMode = "Scroll mode"
    }

    enum Action: Equatable {
        case leftDown(clickCount: Int)
        case leftUp(clickCount: Int)
        case rightClick
        case middleClick
        case shortcut(Shortcut)
        /// Press or release a held key (push-to-talk).
        case keyDown(Shortcut)
        case keyUp(Shortcut)
        /// Vertical palm travel since the last frame, normalized frame units. Positive is up.
        case scrollTravel(dy: CGFloat)
        /// The scroll lever: knuckle height from neutral beyond the dead zone, normalized frame
        /// units. Positive is above neutral, which scrolls down the page; 0 at rest. ScrollPolicy
        /// sets the rate.
        case scrollLever(offset: CGFloat)
        /// Spread change since the last frame, normalized frame units. Positive zooms in.
        case zoom(delta: CGFloat)
        /// Move the control box to the display in this direction, or with none, to the next one.
        case switchDisplay(toward: Direction?)
    }

    /// State changes the UI cares about (sounds, VoiceOver, status text). Not input.
    enum Event: Equatable {
        case tookControl
        case releasedControl
        case paused
        case resumed
        case scrollModeOn
        case scrollModeOff
    }

    /// Progress values for the cursor ring, each 0...1.
    struct Feedback: Equatable {
        /// How close the nearest bound pinch is to clicking. 1 while a pinch is held.
        var pinch: CGFloat = 0
        /// How far along a dwell click is.
        var dwell: CGFloat = 0
        /// How far along the ready pose is.
        var ready: CGFloat = 0
        /// In scroll mode: 1 scrolling down the page, -1 up, 0 at rest.
        var scrollDirection = 0
        /// How far along the pointing sign's hold is. 1 while the sign is held after firing.
        var point: CGFloat = 0
        /// A held scroll has run long enough that letting go keeps the page moving. Set by the
        /// frame pipeline, which owns the scroll policy.
        var cruiseReady = false
        /// The page is cruising: scrolling on its own after the hand let go.
        var cruising = false
    }

    struct Output {
        var mode: Mode
        /// Where the cursor should be, or nil to leave it alone.
        var pointer: CGPoint?
        var actions: [Action]
        /// Human-readable description for the preview, e.g. "Thumb + index pinch: Click / drag".
        var label: String
        var events: [Event] = []
        var feedback = Feedback()
        /// The trigger held or forming this frame, for the preview's gesture panel.
        var trigger: Trigger?
        /// A button went down and the hand hasn't left the click dead zone yet, so `pointer` is
        /// pinned where it was. The pipeline holds the cursor still for as long as this lasts.
        var pointerFrozen = false
    }

    typealias MainHand = Settings.MainHand

    /// Thresholds and behavior flags for recognition. Sourced from `Settings` (and its
    /// `TrackingThresholds`), keeping defaults in one place.
    struct Config {
        var pinchEngage: CGFloat
        var pinchRelease: CGFloat
        var doubleClickInterval: TimeInterval = 0.4
        var pinchDeadZone: CGFloat
        var lostFrameTolerance: Int = 12
        var pinchTieMargin: CGFloat = 0.06
        var halfOpenRelease: TimeInterval
        var neighbourSwapFrames = 3
        var mainHand: MainHand
        var requireReadyPose: Bool
        var readyHold: TimeInterval = 0.5
        var readyStillness: CGFloat = 0.03
        var releaseAfter: TimeInterval = 1.5
        var dwellClick: Bool
        var dwellTime: TimeInterval
        var dwellRadius: CGFloat
        var mirrored: Bool
        var swipeDistance: CGFloat
        var swipeWindow: TimeInterval = 0.25
        var pinchHold: TimeInterval = 0.06
        var minimumFingerLength: CGFloat
        var crossEngage: CGFloat
        var crossRelease: CGFloat
        var crossHold: TimeInterval = 0.3
        var crossDropFrames = 3
        var crossExitHold: TimeInterval = 0.15
        var fistExitHold: TimeInterval
        var twoHandPinchEngage: CGFloat
        var twoHandPinchRelease: CGFloat
        var pointHold: TimeInterval = 0.3
        var neutralSettle: TimeInterval = 0.3
        var scrollDeadZone: CGFloat
        var scrollLever: Bool
        var openHandThumbOut: CGFloat
        var pointingThumbOut: CGFloat
        var facingCameraWidth: CGFloat
        var perFingerPinch: [String: TrackingThresholds.FingerPinch]

        init(_ settings: Settings = Settings()) {
            let t = settings.thresholds
            pinchEngage = CGFloat(settings.pinchEngage)
            pinchRelease = CGFloat(settings.pinchRelease)
            pinchDeadZone = CGFloat(settings.pinchDeadZone)
            halfOpenRelease = t.halfOpenRelease
            mainHand = settings.mainHand
            requireReadyPose = settings.requireReadyPose
            dwellClick = settings.dwellClick
            dwellTime = settings.dwellTime
            dwellRadius = CGFloat(settings.dwellRadius)
            mirrored = settings.mirrored
            swipeDistance = CGFloat(t.swipeDistance)
            minimumFingerLength = CGFloat(t.minimumFingerLength)
            crossEngage = CGFloat(t.crossEngage)
            crossRelease = CGFloat(t.crossRelease)
            fistExitHold = t.fistExitHold
            twoHandPinchEngage = CGFloat(t.twoHandPinchEngage)
            twoHandPinchRelease = CGFloat(t.twoHandPinchRelease)
            scrollDeadZone = CGFloat(t.scrollDeadZone)
            scrollLever = settings.scrollStyle == .lever
            openHandThumbOut = CGFloat(t.openHandThumbOut)
            pointingThumbOut = CGFloat(t.pointingThumbOut)
            facingCameraWidth = CGFloat(t.facingCameraWidth)
            perFingerPinch = t.perFingerPinch
        }

        func effectivePinchEngage(for trigger: Trigger) -> CGFloat {
            guard let custom = perFingerPinch[trigger.rawValue] else { return pinchEngage }
            return CGFloat(custom.engage)
        }

        func effectivePinchRelease(for trigger: Trigger) -> CGFloat {
            guard let custom = perFingerPinch[trigger.rawValue] else { return pinchRelease }
            return CGFloat(custom.release)
        }
    }

    var config: Config
    var map: GestureMap

    private(set) var mode: Mode = .idle
    private(set) var isPaused = false
    private var active: Trigger?
    /// Whether a trigger (pinch, fist, two fingers, both hands) is held right now.
    var isHoldingTrigger: Bool { active != nil }
    var inScrollMode: Bool { scrollMode.active }

    private var lastLeftUpTime: TimeInterval = -1
    private var lastClickCount = 1
    private var frozenPointer: CGPoint?
    private var dragOffset: CGPoint = .zero
    private var lastPalmY: CGFloat?
    private var lastSpread: CGFloat?
    private var lostFrames = 0
    private var lastSeen: TimeInterval = -.infinity
    private var hasControl = false
    /// While paused: the pause trigger that is still physically held.
    private var pauseHeld: Trigger?
    private var events: [Event] = []
    /// When the pointing sign formed with a readable direction, while it holds.
    private var pointingSince: TimeInterval?

    // Modular sub-trackers.
    private var pinch = PinchTracker()
    private var cross = CrossTracker()
    private var swipe = SwipeTracker()
    private var dwellTracker = DwellTracker()
    private var ready = ReadyPoseTracker()
    private var twoFingers = TwoFingerPoseTracker()
    private var scrollMode = ScrollModeTracker()

    /// Consecutive frames needed to start or end the two-finger pose.
    static let poseFrames = TwoFingerPoseTracker.poseFrames

    init(config: Config = Config(), map: GestureMap = .standard) {
        self.config = config
        self.map = map
    }

    /// Swaps the bindings without touching control or pause state (switching apps shouldn't make
    /// you take control again). Anything held under the old bindings is let go first.
    mutating func replaceMap(_ newMap: GestureMap) -> [Action] {
        guard newMap != map else { return [] }
        let released = deactivate(at: -1, asClick: false)
        if let held = pauseHeld, newMap[held] != .pauseTracking { pauseHeld = nil }
        if let held = scrollMode.switchHeld, newMap[held] != .scrollMode { scrollMode.switchHeld = nil }
        swipe.reset()
        map = newMap
        return released
    }

    /// Back to a clean start: no control, not paused, nothing held.
    mutating func reset() {
        self = GestureRecognizer(config: config, map: map)
    }

    /// Lets go of anything held, for when the real input was released behind our back (a camera
    /// stall), without giving up control or ending a pause.
    mutating func releaseHeld() -> [Action] {
        swipe.reset()
        dwellTracker.clearAnchor(requestRearm: true)
        scrollMode.clearTransient()
        if let held = active, map[held] == .pauseTracking || map[held] == .scrollMode { return [] }
        return deactivate(at: -1, asClick: false)
    }

    /// Clears active holds, pending pinch/cross/pointing timers, and (when Ready Pose is required)
    /// hands back control so physical mouse/keyboard input never collides with half-formed gestures
    /// or causes the cursor to jump back on resume. Preserves explicit user pause state.
    mutating func yieldToPhysicalInput() -> [Action] {
        let actions = deactivate(at: -1, asClick: false)
        pinch.clearPendingTimers()
        twoFingers.reset()
        swipe.reset()
        ready.reset()
        dwellTracker.clearAnchor(requestRearm: true)
        cross.reset()
        pointingSince = nil
        scrollMode.clearTransient()
        if config.requireReadyPose {
            hasControl = false
        }
        return actions
    }

    mutating func update(hands: [HandPose], at time: TimeInterval) -> Output {
        events.removeAll()
        guard let primary = Self.primaryHand(hands, prefer: config.mainHand) else {
            lostFrames += 1
            if config.requireReadyPose, hasControl, time - lastSeen > config.releaseAfter {
                hasControl = false
                events.append(.releasedControl)
            }
            if scrollMode.active, time - lastSeen > config.releaseAfter { leaveScrollMode() }
            if lostFrames < config.lostFrameTolerance, mode != .idle {
                return output(mode, pointer: nil, actions: [], label: label(for: mode))
            }
            return lose()
        }
        lostFrames = 0
        lastSeen = time
        let twoFingersReserved = (primary.isTwoFingerPose || twoFingers.held) && twoFingerBound
        pinch.track(primary, map: map, config: config, twoFingersReserved: twoFingersReserved, at: time)
        pinch.trackNeighbourHold(primary, active: active, config: config)
        pinch.trackHalfOpen(primary, active: active, pointerFrozen: frozenPointer != nil, config: config, at: time)
        cross.update(primary, config: config, at: time)
        trackPointing(primary, at: time)
        twoFingers.update(primary, bound: twoFingerBound, crossIsForming: crossIsForming)

        let other = Self.otherHand(hands, primary: primary)

        if isPaused {
            return pausedUpdate(primary: primary, other: other, at: time)
        }
        if config.requireReadyPose, !hasControl {
            return waitingUpdate(primary: primary, at: time)
        }
        if scrollMode.active {
            return scrollModeUpdate(primary: primary, other: other, at: time)
        }
        return controlUpdate(primary: primary, other: other, at: time)
    }

    // MARK: Control states

    private mutating func waitingUpdate(primary: HandPose, at time: TimeInterval) -> Output {
        let released = deactivate(at: -1, asClick: false)
        let progress = ready.progress(primary, config: config, at: time)
        guard progress >= 1 else {
            mode = .waiting
            return output(.waiting, pointer: nil, actions: released, label: Mode.waiting.rawValue,
                          feedback: Feedback(ready: progress))
        }
        hasControl = true
        ready.reset()
        events.append(.tookControl)
        dwellTracker.clearAnchor(requestRearm: true)
        mode = .point
        return output(.point, pointer: primary.pointer, actions: released, label: Mode.point.rawValue,
                      feedback: Feedback(ready: 1))
    }

    private mutating func pausedUpdate(primary: HandPose, other: HandPose?, at time: TimeInterval) -> Output {
        if !Trigger.allCases.contains(where: { map[$0] == .pauseTracking }) {
            return resumeFromPause()
        }
        if Trigger.swipes.contains(where: { map[$0] == .pauseTracking }), primary.isTwoFingerPose {
            if let fired = swipe.detect(primary, config: config, at: time), map[fired] == .pauseTracking {
                return resumeFromPause()
            }
        } else {
            swipe.reset()
        }
        if let held = pauseHeld {
            if !isEngaged(held, primary: primary, other: other, holding: true) { pauseHeld = nil }
        } else if let trigger = Trigger.allCases.first(where: {
            map[$0] == .pauseTracking && isEngaged($0, primary: primary, other: other, holding: false)
        }), heldLongEnough(trigger, at: time) {
            active = trigger
            return resumeFromPause()
        }
        mode = .paused
        let resumeHint = Trigger.allCases.first { map[$0] == .pauseTracking }.map { "\($0.title) to resume" }
        return output(.paused, pointer: nil, actions: [],
                      label: resumeHint.map { "Paused: \($0)" } ?? Mode.paused.rawValue)
    }

    private mutating func resumeFromPause() -> Output {
        isPaused = false
        hasControl = true
        events.append(.resumed)
        dwellTracker.clearAnchor(requestRearm: true)
        mode = .point
        return output(.point, pointer: nil, actions: [], label: "Resumed")
    }

    private mutating func controlUpdate(primary: HandPose, other: HandPose?, at time: TimeInterval) -> Output {
        if !config.requireReadyPose { hasControl = true }

        if twoFingers.held, active == nil || active == .twoFingers {
            return twoFingerUpdate(primary: primary, other: other, posed: primary.isTwoFingerPose, at: time)
        }
        if twoFingerBound, primary.isTwoFingerPose, !crossIsForming, active == nil {
            _ = swipe.detect(primary, config: config, at: time, canFire: false)
        } else {
            swipe.reset()
        }
        var actions: [Action] = []

        if let current = active, !isEngaged(current, primary: primary, other: other, holding: true) {
            actions += deactivate(at: time, asClick: true)
            let reserved = (primary.isTwoFingerPose || twoFingers.held) && twoFingerBound
            pinch.track(primary, map: map, config: config, twoFingersReserved: reserved, at: time)
        }

        var justActivated = false
        if let next = chooseTrigger(primary: primary, other: other, at: time), next != active {
            if active != nil { actions += deactivate(at: time, asClick: false) }
            actions += activate(next, primary: primary, other: other, at: time)
            justActivated = true
            if isPaused {
                mode = .paused
                return output(.paused, pointer: nil, actions: actions, label: "Paused: \(next.title) to resume")
            }
            if scrollMode.active { return scrollModeEntered(actions: actions) }
        }

        if let trigger = active, !justActivated {
            actions += motion(for: trigger, primary: primary, other: other, at: time)
        }

        let action = active.map { map[$0] } ?? .none
        let pointer = pointerOutput(primary: primary, action: action)
        var feedback = Feedback(pinch: pinch.feedback(primary, active: active, map: map, config: config),
                                scrollDirection: Self.scrollDirection(of: actions))
        if active == .indexPoint {
            feedback.point = 1
        } else if pointIsForming, let since = pointingSince {
            feedback.point = min(1, CGFloat((time - since) / config.pointHold))
        }

        if config.dwellClick, active == nil, !crossIsForming, !pointIsForming, let live = primary.pointer {
            let (dwellActions, progress) = dwellTracker.update(at: live, time: time, config: config)
            actions += dwellActions
            feedback.dwell = progress
        } else {
            dwellTracker.clearAnchor(requestRearm: active != nil)
        }

        mode = Self.mode(for: action)
        let label = active.map { "\($0.title): \(map[$0].title)" }
            ?? (pointIsForming ? "\(Trigger.indexPoint.title): hold…" : Mode.point.rawValue)
        var out = output(mode, pointer: pointer, actions: actions, label: label, feedback: feedback)
        out.pointerFrozen = pointer != nil && frozenPointer != nil
        return out
    }

    // MARK: Two fingers

    private mutating func twoFingerUpdate(primary: HandPose, other: HandPose?, posed: Bool, at time: TimeInterval) -> Output {
        dwellTracker.clearAnchor(requestRearm: true)
        var actions: [Action] = []
        var justActivated = false
        if map[.twoFingers] != .none, active != .twoFingers {
            actions += activate(.twoFingers, primary: primary, other: other, at: time)
            justActivated = true
            if isPaused {
                mode = .paused
                return output(.paused, pointer: nil, actions: actions, label: "Paused: \(Trigger.twoFingers.title) to resume")
            }
            if scrollMode.active { return scrollModeEntered(actions: actions) }
        }
        if posed, let fired = swipe.detect(primary, config: config, at: time) {
            actions += tapActions(for: fired)
            if isPaused {
                actions += deactivate(at: time, asClick: false)
                mode = .paused
                return output(.paused, pointer: nil, actions: actions, label: "Paused: \(fired.title) to resume")
            }
            if scrollMode.active {
                actions += deactivate(at: time, asClick: false)
                return scrollModeEntered(actions: actions)
            }
            mode = .swipe
            return output(.swipe, pointer: nil, actions: actions, label: fired.title)
        }
        if active == .twoFingers, !justActivated {
            actions += motion(for: .twoFingers, primary: primary, other: other, at: time)
        }
        guard active == .twoFingers else {
            mode = .swipe
            return output(.swipe, pointer: nil, actions: actions, label: Mode.swipe.rawValue)
        }
        let action = map[.twoFingers]
        mode = Self.mode(for: action)
        return output(mode, pointer: nil, actions: actions, label: "\(Trigger.twoFingers.title): \(action.title)",
                      feedback: Feedback(scrollDirection: Self.scrollDirection(of: actions)))
    }

    private static func scrollDirection(of actions: [Action]) -> Int {
        for action in actions {
            switch action {
            case .scrollTravel(let value), .scrollLever(let value):
                if value != 0 { return value > 0 ? 1 : -1 }
            default: break
            }
        }
        return 0
    }

    // MARK: Scroll mode

    private mutating func scrollModeUpdate(primary: HandPose, other: HandPose?, at time: TimeInterval) -> Output {
        mode = .scrollMode
        dwellTracker.clearAnchor(requestRearm: true)
        var actions = deactivate(at: -1, asClick: false)
        let switches = Trigger.allCases.filter { map[$0] == .scrollMode }
        guard !switches.isEmpty else { return scrollModeLeft(actions: actions) }
        if Trigger.swipes.contains(where: { map[$0] == .scrollMode }), primary.isTwoFingerPose {
            if let fired = swipe.detect(primary, config: config, at: time), map[fired] == .scrollMode {
                return scrollModeLeft(actions: actions)
            }
        } else {
            swipe.reset()
        }
        var forming = false
        if let held = scrollMode.switchHeld {
            if !isEngaged(held, primary: primary, other: other, holding: true) {
                scrollMode.switchHeld = nil
                scrollMode.neutral = nil
            }
        } else if let trigger = switches.first(where: { isEngaged($0, primary: primary, other: other, holding: false) }) {
            if heldLongEnough(trigger, at: time) {
                active = trigger
                return scrollModeLeft(actions: actions)
            }
            forming = true
        }
        if primary.isFist, map[.fist] != .scrollMode {
            let since = scrollMode.fistSince ?? time
            scrollMode.fistSince = since
            if time - since >= config.fistExitHold {
                leaveScrollMode()
                actions += activate(.fist, primary: primary, other: other, at: time)
                return scrollModeLeft(actions: actions)
            }
            return output(.scrollMode, pointer: nil, actions: actions, label: "Scroll mode: hold the fist to leave")
        }
        scrollMode.fistSince = nil
        guard scrollMode.switchHeld == nil, !forming, let knuckles = primary.knuckleCenter else {
            return output(.scrollMode, pointer: nil, actions: actions, label: "Scroll mode: let go, then rest your hand")
        }
        guard let offset = scrollMode.leverOffset(knuckles: knuckles, settle: config.neutralSettle,
                                                  deadZone: config.scrollDeadZone, at: time) else {
            return output(.scrollMode, pointer: nil, actions: actions, label: "Scroll mode: rest your hand")
        }
        actions.append(.scrollLever(offset: offset))
        let direction = Self.scrollDirection(of: actions)
        let label = ["Scroll mode: scrolling up", "Scroll mode: at rest", "Scroll mode: scrolling down"][direction + 1]
        return output(.scrollMode, pointer: nil, actions: actions, label: label,
                      feedback: Feedback(scrollDirection: direction))
    }

    private mutating func enterScrollMode(heldBy trigger: Trigger?) {
        scrollMode.enter(heldBy: trigger)
        events.append(.scrollModeOn)
    }

    private mutating func leaveScrollMode() {
        if scrollMode.leave() { events.append(.scrollModeOff) }
    }

    private mutating func scrollModeEntered(actions: [Action]) -> Output {
        mode = .scrollMode
        return output(.scrollMode, pointer: nil, actions: actions, label: "Scroll mode: let go, then rest your hand")
    }

    private mutating func scrollModeLeft(actions: [Action]) -> Output {
        leaveScrollMode()
        dwellTracker.clearAnchor(requestRearm: true)
        mode = .point
        return output(.point, pointer: nil, actions: actions, label: "Pointer")
    }

    /// Signed horizontal travel, rejecting vertical scrolling with a sideways component.
    /// Shared with the gesture check so its flick readings use the same direction guard.
    static func swipeTravel(from start: CGPoint, to end: CGPoint) -> CGFloat {
        SwipeTracker.travel(from: start, to: end)
    }

    private mutating func tapActions(for trigger: Trigger) -> [Action] {
        switch map[trigger] {
        case .leftButton: return [.leftDown(clickCount: 1), .leftUp(clickCount: 1)]
        case .rightClick: return [.rightClick]
        case .middleClick: return [.middleClick]
        case .shortcut(let s): return s == GestureAction.unsetKey ? [] : [.shortcut(s)]
        case .holdKey(let s): return s == GestureAction.unsetKey ? [] : [.keyDown(s), .keyUp(s)]
        case .pauseTracking:
            isPaused = true
            events.append(.paused)
            return []
        case .scrollMode:
            enterScrollMode(heldBy: nil)
            return []
        case .switchDisplay: return [.switchDisplay(toward: nil)]
        case .scroll, .zoom, .none: return []
        }
    }

    // MARK: Trigger detection

    private func isEngaged(_ trigger: Trigger, primary: HandPose, other: HandPose?, holding: Bool) -> Bool {
        let canStart = { TriggerReading.of(trigger, primary: primary, other: other, config: self.config).canStart }
        switch trigger {
        case .fist:
            return canStart()
        case .twoHandPinch:
            guard holding else { return canStart() }
            guard let other else { return false }
            return PinchTracker.distance(primary, .indexTip) < config.twoHandPinchRelease
                && PinchTracker.distance(other, .indexTip) < config.twoHandPinchRelease
        case .swipeLeft, .swipeRight:
            return false
        case .twoFingers:
            return twoFingers.held
        case .crossedFingers:
            return cross.crossed
        case .indexPoint:
            return holding ? primary.isPointingSign(thumbOut: config.pointingThumbOut) : pointingSince != nil
        case .indexPinch, .middlePinch, .ringPinch, .littlePinch:
            guard holding else { return canStart() }
            return pinch.isHeld(trigger, active: active, hand: primary, config: config)
        }
    }

    private func chooseTrigger(primary: HandPose, other: HandPose?, at time: TimeInterval) -> Trigger? {
        let bound: (Trigger) -> Bool = { self.map[$0] != .none }
        if bound(.twoHandPinch), isEngaged(.twoHandPinch, primary: primary, other: other, holding: active == .twoHandPinch) {
            return .twoHandPinch
        }
        if active == .twoHandPinch { return nil }
        if bound(.crossedFingers), cross.crossed {
            return heldLongEnough(.crossedFingers, at: time) ? .crossedFingers : nil
        }
        if active == .crossedFingers { return nil }
        if bound(.fist), primary.isFist { return .fist }
        if active == .fist { return nil }
        if bound(.indexPoint), pointingSince != nil {
            return heldLongEnough(.indexPoint, at: time) ? .indexPoint : nil
        }
        if active == .indexPoint { return nil }
        if active != nil { return nil }
        guard let candidate = pinch.pinchSince?.trigger, heldLongEnough(candidate, at: time) else { return nil }
        return candidate
    }

    private mutating func trackPointing(_ hand: HandPose, at time: TimeInterval) {
        guard pointDirection(hand) != nil else {
            pointingSince = nil
            return
        }
        if pointingSince == nil { pointingSince = time }
    }

    private func pointDirection(_ hand: HandPose) -> Direction? {
        TriggerReading.of(.indexPoint, primary: hand, other: nil, config: config).direction
    }

    private var crossIsForming: Bool { cross.crossed && map[.crossedFingers] != .none }
    private var pointIsForming: Bool { pointingSince != nil && map[.indexPoint] != .none }
    private var twoFingerBound: Bool { map[.twoFingers] != .none || Trigger.swipes.contains { map[$0] != .none } }

    private func heldLongEnough(_ trigger: Trigger, at time: TimeInterval) -> Bool {
        if trigger == .crossedFingers {
            return cross.isHeldLongEnough(inScrollMode: scrollMode.active, config: config, at: time)
        }
        if trigger == .indexPoint {
            return pointingSince.map { time - $0 >= config.pointHold } ?? false
        }
        guard Trigger.pinches.contains(trigger) else { return true }
        return pinch.isHeldLongEnough(trigger, config: config, at: time)
    }

    // MARK: Activation

    private mutating func activate(_ trigger: Trigger, primary: HandPose, other: HandPose?, at time: TimeInterval) -> [Action] {
        active = trigger
        lastPalmY = primary.palmCenter?.y
        lastSpread = spread(primary, other)
        scrollMode.neutral = nil
        pinch.clearOpenedFingers()
        switch map[trigger] {
        case .leftButton:
            let count = (time - lastLeftUpTime) < config.doubleClickInterval ? lastClickCount + 1 : 1
            lastClickCount = count
            frozenPointer = primary.pointer
            dragOffset = .zero
            return [.leftDown(clickCount: count)]
        case .rightClick: return [.rightClick]
        case .middleClick: return [.middleClick]
        case .shortcut(let s): return s == GestureAction.unsetKey ? [] : [.shortcut(s)]
        case .holdKey(let s): return s == GestureAction.unsetKey ? [] : [.keyDown(s)]
        case .pauseTracking:
            isPaused = true
            pauseHeld = trigger
            active = nil
            events.append(.paused)
            return []
        case .scrollMode:
            enterScrollMode(heldBy: trigger)
            active = nil
            return []
        case .switchDisplay:
            return [.switchDisplay(toward: trigger == .indexPoint ? pointDirection(primary) : nil)]
        case .scroll, .zoom, .none: return []
        }
    }

    private mutating func deactivate(at time: TimeInterval, asClick: Bool) -> [Action] {
        guard let trigger = active else { return [] }
        active = nil
        frozenPointer = nil
        dragOffset = .zero
        lastPalmY = nil
        lastSpread = nil
        pinch.clearOnDeactivate()
        switch map[trigger] {
        case .leftButton:
            lastLeftUpTime = asClick ? time : -1
            return [.leftUp(clickCount: lastClickCount)]
        case .holdKey(let s):
            return s == GestureAction.unsetKey ? [] : [.keyUp(s)]
        default:
            return []
        }
    }

    private mutating func motion(for trigger: Trigger, primary: HandPose, other: HandPose?, at time: TimeInterval) -> [Action] {
        switch map[trigger] {
        case .scroll:
            if config.scrollLever {
                guard let knuckles = primary.knuckleCenter,
                      let offset = scrollMode.leverOffset(knuckles: knuckles, settle: 0,
                                                          deadZone: config.scrollDeadZone, at: time) else { return [] }
                return [.scrollLever(offset: offset)]
            }
            guard let y = primary.palmCenter?.y else { return [] }
            defer { lastPalmY = y }
            guard let previous = lastPalmY else { return [] }
            return [.scrollTravel(dy: y - previous)]
        case .zoom:
            if trigger == .twoHandPinch {
                guard let s = spread(primary, other) else { return [] }
                defer { lastSpread = s }
                guard let previous = lastSpread else { return [] }
                return [.zoom(delta: s - previous)]
            }
            guard let y = primary.palmCenter?.y else { return [] }
            defer { lastPalmY = y }
            guard let previous = lastPalmY else { return [] }
            return [.zoom(delta: y - previous)]
        default:
            return []
        }
    }

    private func spread(_ primary: HandPose, _ other: HandPose?) -> CGFloat? {
        guard let a = primary.pointer, let b = other?.pointer else { return nil }
        return a.distance(to: b)
    }

    // MARK: Pointer

    private mutating func pointerOutput(primary: HandPose, action: GestureAction) -> CGPoint? {
        guard let live = primary.pointer else { return nil }
        switch action.shape {
        case .motion:
            return nil
        case .inert, .tap:
            return live
        case .button:
            if let frozen = frozenPointer, live.distance(to: frozen) < config.pinchDeadZone {
                return frozen
            }
            if let frozen = frozenPointer {
                dragOffset = CGPoint(x: frozen.x - live.x, y: frozen.y - live.y)
                frozenPointer = nil
            }
            return CGPoint(x: live.x + dragOffset.x, y: live.y + dragOffset.y)
        }
    }

    private mutating func lose() -> Output {
        let actions = deactivate(at: -1, asClick: false)
        pauseHeld = nil
        pinch.clearPendingTimers()
        twoFingers.reset()
        swipe.reset()
        ready.reset()
        dwellTracker.resetOnLose()
        cross.reset()
        pointingSince = nil
        scrollMode.clearTransient()
        mode = .idle
        return output(.idle, pointer: nil, actions: actions, label: isPaused ? "Paused" : Mode.idle.rawValue)
    }

    private func label(for mode: Mode) -> String { mode.rawValue }

    private func output(_ mode: Mode, pointer: CGPoint?, actions: [Action], label: String,
                        feedback: Feedback = Feedback()) -> Output {
        Output(mode: mode, pointer: pointer, actions: actions, label: label, events: events, feedback: feedback,
               trigger: active ?? scrollMode.switchHeld ?? (pointIsForming ? .indexPoint : nil))
    }

    private static func mode(for action: GestureAction) -> Mode {
        switch action {
        case .leftButton: return .drag
        case .scroll: return .scroll
        case .zoom: return .zoom
        default: return .point
        }
    }

    /// The hand that drives the cursor. With two visible, prefer the chosen one; with one visible,
    /// use it whichever it is, since Vision sometimes reports chirality as unknown.
    static func primaryHand(_ hands: [HandPose], prefer main: MainHand = .right) -> HandPose? {
        switch main {
        case .right: return hands.first { $0.chirality == .right } ?? hands.first
        case .left: return hands.first { $0.chirality == .left } ?? hands.first
        case .either: return hands.first
        }
    }

    /// The second hand, for the two-hand pinch: one Vision says is the other hand if there is one.
    static func otherHand(_ hands: [HandPose], primary: HandPose) -> HandPose? {
        guard hands.count >= 2 else { return nil }
        return hands.first { $0 != primary && $0.chirality != primary.chirality } ?? hands.first { $0 != primary }
    }
}
