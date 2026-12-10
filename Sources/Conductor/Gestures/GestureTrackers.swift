import CoreGraphics
import Foundation

/// Tracks pinch closing, hold timing, finger-reopen guards, neighbouring-tip swap resilience, and
/// half-open click release. Extracted from `GestureRecognizer` to keep state resets local.
struct PinchTracker {
    /// The pinch that's closed this frame and when it closed, whether or not it engaged.
    private(set) var pinchSince: (trigger: Trigger, time: TimeInterval)?
    /// Fingertips seen clear of the thumb since the last trigger started or ended.
    private(set) var openedFingers: Set<HandJoint> = Set(Trigger.pinches.compactMap(\.fingertip))
    /// Frames in a row that the held pinch's own fingertip has read as open.
    private(set) var neighbourFrames = 0
    /// Since when a click has sat half open without dragging, and whether that's long enough to let go.
    private var halfOpenSince: TimeInterval?
    private(set) var clickOpened = false

    private static let neighbours: [Trigger: [Trigger]] = [
        .middlePinch: [.indexPinch, .ringPinch],
        .ringPinch: [.middlePinch, .littlePinch],
        .littlePinch: [.ringPinch],
    ]

    mutating func clearOpenedFingers() {
        openedFingers.removeAll()
    }

    mutating func clearOnDeactivate() {
        openedFingers.removeAll()
        neighbourFrames = 0
        halfOpenSince = nil
        clickOpened = false
    }

    mutating func clearPendingTimers() {
        pinchSince = nil
        neighbourFrames = 0
        halfOpenSince = nil
        clickOpened = false
    }

    /// Remembers when the closed pinch closed, and which fingertips have been clear of the thumb.
    mutating func track(_ hand: HandPose, map: GestureMap, config: GestureRecognizer.Config,
                        twoFingersReserved: Bool, at time: TimeInterval) {
        for trigger in Trigger.pinches {
            guard let tip = trigger.fingertip else { continue }
            if Self.distance(hand, tip) > config.effectivePinchRelease(for: trigger) {
                openedFingers.insert(tip)
            }
        }
        if let pinch = closedPinch(hand, map: map, config: config, twoFingersReserved: twoFingersReserved) {
            if pinchSince?.trigger != pinch { pinchSince = (pinch, time) }
        } else {
            pinchSince = nil
        }
    }

    mutating func trackNeighbourHold(_ hand: HandPose, active: Trigger?, config: GestureRecognizer.Config) {
        guard let active, let tip = active.fingertip,
              Self.distance(hand, tip) >= config.effectivePinchRelease(for: active) else {
            neighbourFrames = 0
            return
        }
        neighbourFrames += 1
    }

    mutating func trackHalfOpen(_ hand: HandPose, active: Trigger?, pointerFrozen: Bool,
                                config: GestureRecognizer.Config, at time: TimeInterval) {
        guard let active, let tip = active.fingertip, pointerFrozen,
              Self.distance(hand, tip) >= config.effectivePinchEngage(for: active) else {
            halfOpenSince = nil
            clickOpened = false
            return
        }
        let since = halfOpenSince ?? time
        halfOpenSince = since
        clickOpened = time - since >= config.halfOpenRelease
    }

    func isHeld(_ trigger: Trigger, active: Trigger?, hand: HandPose, config: GestureRecognizer.Config) -> Bool {
        if trigger == active, clickOpened { return false }
        let release = config.effectivePinchRelease(for: trigger)
        if Self.distance(hand, trigger.fingertip!) < release { return true }
        return trigger != .indexPinch && neighbourFrames <= config.neighbourSwapFrames
            && Self.neighbours[trigger, default: []].contains { neighbour in
                Self.distance(hand, neighbour.fingertip!) < config.effectivePinchRelease(for: neighbour)
            }
    }

    func isHeldLongEnough(_ trigger: Trigger, config: GestureRecognizer.Config, at time: TimeInterval) -> Bool {
        guard let since = pinchSince, since.trigger == trigger else { return false }
        return time - since.time >= config.pinchHold
    }

    func closedPinch(_ hand: HandPose, map: GestureMap, config: GestureRecognizer.Config,
                     twoFingersReserved: Bool) -> Trigger? {
        if twoFingersReserved { return nil }
        let closed = Trigger.pinches
            .filter { map[$0] != .none && openedFingers.contains($0.fingertip!) }
            .compactMap { pinch -> (Trigger, CGFloat)? in
                let reading = TriggerReading.of(pinch, primary: hand, other: nil, config: config)
                return reading.canStart ? reading.value.map { (pinch, $0) } : nil
            }
            .sorted { $0.1 < $1.1 }
        guard let nearest = closed.first else { return nil }
        if nearest.0 == .indexPinch { return .indexPinch }
        return closed.filter { $0.1 - nearest.1 <= config.pinchTieMargin }
            .max { Trigger.pinches.firstIndex(of: $0.0)! < Trigger.pinches.firstIndex(of: $1.0)! }?.0
    }

    func feedback(_ hand: HandPose, active: Trigger?, map: GestureMap, config: GestureRecognizer.Config) -> CGFloat {
        if let active, active.fingertip != nil, map[active].shape != .motion { return 1 }
        var best: CGFloat = 0
        for trigger in Trigger.pinches where map[trigger] != .none && map[trigger].shape != .motion {
            guard let tip = trigger.fingertip, TriggerReading.pinchFingerClear(hand, tip, config: config) else { continue }
            let engage = config.effectivePinchEngage(for: trigger)
            let release = config.effectivePinchRelease(for: trigger)
            guard release > engage else { continue }
            let dist = Self.distance(hand, tip)
            let progress = ((release - dist) / (release - engage)).clamped(to: 0...1)
            if progress > best { best = progress }
        }
        return best
    }

    static func distance(_ hand: HandPose, _ fingertip: HandJoint) -> CGFloat {
        hand.normalizedDistance(.thumbTip, fingertip) ?? .infinity
    }
}

/// Tracks crossed index/middle fingers with hysteresis and occlusion dropout tolerance.
struct CrossTracker {
    private(set) var crossed = false
    private(set) var crossedSince: TimeInterval?
    private var uncrossedFrames = 0
    private var crossDropped: TimeInterval = 0
    private var lastCrossTime: TimeInterval?

    mutating func update(_ hand: HandPose, config: GestureRecognizer.Config, at time: TimeInterval) {
        let sinceLast = lastCrossTime.map { time - $0 } ?? 0
        lastCrossTime = time
        let reads = crossed
            ? (hand.fingerCross(holding: true, facingWidth: config.facingCameraWidth) ?? -.infinity) > config.crossRelease
            : TriggerReading.of(.crossedFingers, primary: hand, other: nil, config: config).canStart
        if reads {
            crossed = true
            uncrossedFrames = 0
        } else if crossed {
            uncrossedFrames += 1
            if uncrossedFrames > config.crossDropFrames {
                crossed = false
                uncrossedFrames = 0
            } else {
                crossDropped += sinceLast
            }
        }
        if !crossed {
            crossedSince = nil
            crossDropped = 0
        } else if crossedSince == nil {
            crossedSince = time
            crossDropped = 0
        }
    }

    func isHeldLongEnough(inScrollMode: Bool, config: GestureRecognizer.Config, at time: TimeInterval) -> Bool {
        let hold = inScrollMode ? config.crossExitHold : config.crossHold
        return crossedSince.map { time - $0 - crossDropped >= hold } ?? false
    }

    mutating func reset() {
        crossed = false
        crossedSince = nil
        uncrossedFrames = 0
        crossDropped = 0
        lastCrossTime = nil
    }
}

/// Tracks two-finger sideways flicks and blocks the return stroke until the hand rests.
struct SwipeTracker {
    private var trail: [(time: TimeInterval, point: CGPoint)] = []
    private var fired = false

    /// Signed horizontal travel, rejecting vertical scrolling with a sideways component.
    static func travel(from start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x, dy = end.y - start.y
        return abs(dx) >= abs(dy) * 1.5 ? dx : 0
    }

    mutating func detect(_ hand: HandPose, config: GestureRecognizer.Config, at time: TimeInterval,
                         canFire: Bool = true) -> Trigger? {
        guard let point = hand.knuckleCenter else { return nil }
        trail.append((time, point))
        trail.removeAll { time - $0.time > max(config.swipeWindow, 0.3) }
        guard canFire, let first = trail.first else { return nil }
        if fired {
            if time - first.time >= 0.25,
               trail.allSatisfy({ $0.point.distance(to: point) < 0.008 }) {
                fired = false
                trail = [(time, point)]
            }
            return nil
        }
        guard let start = trail.first(where: { time - $0.time <= config.swipeWindow }) else { return nil }
        let dx = Self.travel(from: start.point, to: point) * (config.mirrored ? -1 : 1)
        guard abs(dx) >= config.swipeDistance else { return nil }
        fired = true
        return dx < 0 ? .swipeLeft : .swipeRight
    }

    mutating func reset() {
        trail.removeAll()
        fired = false
    }
}

/// Tracks stillness dwell clicking and post-click rearm distance.
struct DwellTracker {
    private var anchor: CGPoint?
    private var start: TimeInterval = 0
    private var blockedAt: CGPoint?
    private var rearm = false

    mutating func clearAnchor(requestRearm: Bool) {
        anchor = nil
        if requestRearm { rearm = true }
    }

    mutating func resetOnLose() {
        anchor = nil
    }

    mutating func update(at point: CGPoint, time: TimeInterval,
                         config: GestureRecognizer.Config) -> ([GestureRecognizer.Action], CGFloat) {
        if rearm {
            rearm = false
            blockedAt = point
            anchor = nil
            return ([], 0)
        }
        if let blocked = blockedAt {
            guard point.distance(to: blocked) > config.dwellRadius * 2 else { return ([], 0) }
            blockedAt = nil
        }
        if let anchor, point.distance(to: anchor) <= config.dwellRadius {
            let progress = CGFloat((time - start) / config.dwellTime)
            if progress >= 1 {
                self.anchor = nil
                blockedAt = point
                return ([.leftDown(clickCount: 1), .leftUp(clickCount: 1)], 1)
            }
            return ([], progress)
        }
        anchor = point
        start = time
        return ([], 0)
    }
}

/// Tracks the open-hand stillness hold that takes control when Ready Pose is required.
struct ReadyPoseTracker {
    private var start: TimeInterval?
    private var anchor: CGPoint?

    mutating func progress(_ hand: HandPose, config: GestureRecognizer.Config, at time: TimeInterval) -> CGFloat {
        guard hand.isOpenHand(thumbOut: config.openHandThumbOut), let p = hand.pointer else {
            start = nil
            return 0
        }
        if let start, let anchor, p.distance(to: anchor) <= config.readyStillness {
            return min(1, CGFloat((time - start) / config.readyHold))
        }
        start = time
        anchor = p
        return 0
    }

    mutating func reset() {
        start = nil
        anchor = nil
    }
}

/// Debounces the two-finger pose so passing through it doesn't scroll or swipe.
struct TwoFingerPoseTracker {
    static let poseFrames = 3
    private(set) var held = false
    private var posedFrames = 0
    private var unposedFrames = 0

    mutating func update(_ hand: HandPose, bound: Bool, crossIsForming: Bool) {
        let posed = hand.isTwoFingerPose && !crossIsForming
        if posed { posedFrames += 1; unposedFrames = 0 } else { unposedFrames += 1; posedFrames = 0 }
        held = bound && (held ? unposedFrames < Self.poseFrames : posedFrames >= Self.poseFrames)
    }

    mutating func reset() {
        held = false
        posedFrames = 0
        unposedFrames = 0
    }
}

/// Holds scroll-mode active state, neutral lever settling, and fist-exit hold timing.
struct ScrollModeTracker {
    private(set) var active = false
    var switchHeld: Trigger?
    var neutral: (y: CGFloat, lockedAt: TimeInterval)?
    var fistSince: TimeInterval?

    mutating func enter(heldBy trigger: Trigger?) {
        active = true
        switchHeld = trigger
        neutral = nil
    }

    mutating func leave() -> Bool {
        guard active else { return false }
        active = false
        switchHeld = nil
        neutral = nil
        fistSince = nil
        return true
    }

    /// Knuckle height from neutral, less the dead zone, signed. Nil while settling.
    mutating func leverOffset(knuckles: CGPoint, settle: TimeInterval, deadZone: CGFloat,
                              at time: TimeInterval) -> CGFloat? {
        if neutral == nil { neutral = (knuckles.y, time + settle) }
        if let settling = neutral, time < settling.lockedAt {
            neutral = (knuckles.y, settling.lockedAt)
            return nil
        }
        let offset = knuckles.y - (neutral?.y ?? knuckles.y)
        let excess = max(0, abs(offset) - deadZone)
        return offset < 0 ? -excess : excess
    }

    mutating func clearTransient() {
        neutral = nil
        fistSince = nil
    }
}
