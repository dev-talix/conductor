import CoreGraphics
import Foundation

/// Turns what the recognizer measured for scrolling into wheel pixels, and keeps the page moving
/// after the hand lets go: a flick coasts and slows to a stop like a trackpad, and a lever held
/// steady long enough cruises at its speed. One owner for live scrolling, the lever's rate,
/// coasting, cruising, and everything that ends them: a click, another gesture, a pause, leaving
/// scroll mode, a stall. It decides all of that from the recognizer's output, plus whether the
/// hand is plainly open, which a cruise waits to see before it starts.
struct ScrollPolicy {
    /// User speed multiplier.
    private(set) var gain: CGFloat = 1
    /// Keep scrolling after the hand lets go. Off means the page stops with the hand. Palm travel
    /// coasts from a flick; a held lever cruises once it has been held `cruiseAfter`.
    private(set) var momentum = true

    /// Full-frame palm travel of 1.0 scrolls this many pixels. Tuned so a relaxed 10 cm hand
    /// move scrolls about a screen's worth.
    static let pixelsPerFrame: CGFloat = 4000
    /// Lever speed: frame units of travel per second for each unit of knuckle offset past the dead
    /// zone. At 4, an offset 0.05 past the dead zone scrolls 800 px/s at the default speed.
    static let leverRate: CGFloat = 4
    /// Coasting keeps this fraction of its speed per second: 0.9 per frame at 30 fps.
    static let decayPerSecond: CGFloat = 0.042
    /// Below this many pixels per frame, coasting stops.
    static let stopBelow: CGFloat = 1
    /// A flick must be at least this fast (pixels per frame) to coast at all.
    static let startAbove: CGFloat = 6
    /// Speeds are kept per frame at this rate; other frame rates are scaled to it.
    static let referenceFrame: TimeInterval = 1.0 / 30
    /// The longest gap one frame may cover, so a stall or a dropped frame can't become one giant step.
    static let longestFrame: TimeInterval = 0.1
    /// Seconds a held lever must scroll one way before opening the hand leaves the page cruising.
    /// Nikhil read by holding a fist off centre for 74 to 144 seconds at a time; his scrolls to
    /// a spot lasted 1 to 4. In the same log 17 of 18 fists opened with the lever still off
    /// centre, so cruising from every release would have run on nearly every time he stopped.
    static let cruiseAfter: TimeInterval = 5
    /// A lever back at rest, or with the hand dropped out, for longer than this starts
    /// `cruiseAfter` over. His long holds dipped into the dead zone on 1 to 8 frames in a hundred.
    static let cruiseLapse: TimeInterval = 0.5
    /// The cruise takes the lever's average speed over this long, ending `cruiseSkip` before the
    /// last reading: opening the hand moves the knuckles, and the last frames show it.
    static let cruiseWindow: TimeInterval = 1
    static let cruiseSkip: TimeInterval = 0.2
    /// The share of that average the lever must still read over its last `cruiseEnding` for
    /// letting go to cruise, so a hand brought back to rest, or eased most of the way there,
    /// stops the page as it always has. Of 14 fists that opened mid-scroll in recorded logs, 13
    /// read 0.58 of their steady speed or more over their last three frames.
    static let cruiseKeeps: CGFloat = 0.5
    static let cruiseEnding: TimeInterval = 0.1
    /// A hand back in view this long after the recognizer gave it up for gone stops a cruise.
    /// Shorter, and the flicker of a hand being lowered out of the picture would stop the cruise
    /// it just started.
    static let cruiseReturn: TimeInterval = 1
    /// After the lever lets go, the hand has this long to show four open fingers for the cruise
    /// to start. The frame a fist ends on isn't proof it opened: a fist sinking out of the
    /// picture loses a fingertip first and stops reading as a fist, and so does one whose
    /// binding an app switch just took away.
    static let cruiseOpenWithin: TimeInterval = 0.3
    /// A cruise ends by itself after this long, so one nobody is watching doesn't run all day.
    static let cruiseLongest: TimeInterval = 600

    private var recent: [CGFloat] = []
    /// Pixels per reference frame while coasting.
    private var velocity: CGFloat = 0
    private var wasScrolling = false
    private var wasScrollMode = false
    private var lastTime: TimeInterval?
    /// When the last lever reading came in. Nil after a frame without one, so the lever starts over.
    private var lastLeverTime: TimeInterval?
    /// A held lever's run one way: when it started, when it last read off centre that way, and
    /// its recent speeds in pixels per second, frames at rest included.
    private var run: (direction: Int, since: TimeInterval, lastOff: TimeInterval)?
    private var runSpeeds: [(time: TimeInterval, speed: CGFloat)] = []
    /// Since when no hand has been in view.
    private var goneSince: TimeInterval?
    /// A cruise waiting to see the hand open (see `cruiseOpenWithin`), at this speed.
    private var pendingCruise: (velocity: CGFloat, until: TimeInterval)?
    /// The page is moving at `velocity` with nothing holding it, and doesn't slow down.
    private(set) var cruising = false
    private var cruiseSince: TimeInterval = 0
    /// The lever has run long enough that opening the hand would cruise, if it's still off
    /// centre when it does.
    private(set) var cruiseArmed = false

    /// Takes new settings. Turning momentum off ends a coast in progress. Nothing else resets:
    /// settings arrive on every refresh (a slider drag, an app switch), and the lever must not
    /// skip a frame for that.
    mutating func apply(gain: CGFloat, momentum: Bool) {
        self.gain = gain
        if self.momentum, !momentum { stop() }
        self.momentum = momentum
    }

    /// Pixels to post this frame, or nil. `paused` is whether tracking is paused, which the output
    /// doesn't show once the hand is gone. `handOpen` is HandPose.fingersOpen for the hand in control.
    mutating func pixels(for recognized: GestureRecognizer.Output, paused: Bool, handOpen: Bool = false,
                         at time: TimeInterval) -> Int32? {
        let inScrollMode = recognized.mode == .scrollMode
        let scrolling = recognized.mode == .scroll || inScrollMode
        var travel: CGFloat?
        var lever: CGFloat?
        for action in recognized.actions {
            switch action {
            case .scrollTravel(let dy): travel = (travel ?? 0) + dy
            case .scrollLever(let offset): lever = offset
            default: break
            }
        }
        defer {
            wasScrolling = scrolling
            wasScrollMode = inScrollMode
            lastTime = time
        }
        // A click, a new gesture, or a pause stops a coast or a cruise. Scroll mode never coasts:
        // the page stops when it ends, hand or not, and switching into it stops a cruise. A hand
        // raised again stops a cruise it walked away from, whatever shape it's in, and so does
        // any hand once control has been handed back: there a fist alone would do nothing.
        let returned = recognized.mode != .idle && (goneSince.map { time - $0 >= Self.cruiseReturn } ?? false)
        goneSince = recognized.mode == .idle ? goneSince ?? time : nil
        let interrupted = paused || [.drag, .zoom, .paused].contains(recognized.mode)
            || recognized.actions.contains(where: Self.endsCoast)
            || (wasScrollMode && !inScrollMode)
            || (cruising && (returned || inScrollMode || recognized.mode == .waiting
                             || time - cruiseSince > Self.cruiseLongest))
        if interrupted {
            stop()
            return nil
        }
        if let lever {
            // The first reading, or the first after a gap, only starts the clock.
            let held = lastLeverTime.map { min(time - $0, Self.longestFrame) } ?? 0
            // A lever reading takes over from a coast or a cruise: a fist stops the page.
            velocity = 0
            recent.removeAll()
            cruising = false
            pendingCruise = nil
            lastLeverTime = time
            // Scroll mode never keeps going on its own, so only a held trigger's lever counts.
            if inScrollMode { endRun() } else { trackRun(lever, at: time) }
            return Self.wheel(pixels(forTravel: lever * Self.leverRate * CGFloat(held)))
        }
        lastLeverTime = nil
        let dt = min(lastTime.map { time - $0 } ?? Self.referenceFrame, Self.longestFrame)
        if let travel {
            let live = pixels(forTravel: travel)
            cruising = false
            pendingCruise = nil
            endRun()
            velocity = 0
            // Kept per reference frame, so a faster camera doesn't read as a slower flick.
            recent.append(live * CGFloat(Self.referenceFrame / max(dt, 0.001)))
            if recent.count > 4 { recent.removeFirst() }
            return Self.wheel(live)
        }
        if wasScrolling, !scrolling {
            // An opened hand, still in view, is the one way into a cruise. A hand that leaves the
            // picture mid-scroll stops the page: half the fists that dropped out in recorded
            // logs read level to their last frame, so sinking can't be told from vanishing.
            if recognized.mode == .point, let speed = cruiseSpeed() {
                pendingCruise = (speed, time + Self.cruiseOpenWithin)
            }
            endRun()
            if momentum { release() } else { recent.removeAll() }
        }
        if let pending = pendingCruise {
            if recognized.mode != .point || time > pending.until {
                pendingCruise = nil
            } else if handOpen {
                pendingCruise = nil
                velocity = pending.velocity
                cruising = true
                cruiseSince = time
            }
        }
        if cruising { return Self.wheel(velocity * CGFloat(dt / Self.referenceFrame)) }
        guard !scrolling, abs(velocity) >= Self.stopBelow else {
            if !scrolling { velocity = 0 }
            return nil
        }
        let step = velocity * CGFloat(dt / Self.referenceFrame)
        velocity *= pow(Self.decayPerSecond, CGFloat(dt))
        return Self.wheel(step)
    }

    /// Forgets all motion: no coast, no cruise, no flick samples, and the lever starts over.
    mutating func stop() {
        velocity = 0
        recent.removeAll()
        lastLeverTime = nil
        cruising = false
        pendingCruise = nil
        endRun()
    }

    /// Follows a held lever's run in one direction, and arms the cruise once it has lasted
    /// `cruiseAfter`. Frames at rest are part of the run until they outlast `cruiseLapse`.
    private mutating func trackRun(_ lever: CGFloat, at time: TimeInterval) {
        guard momentum else { return endRun() }
        let direction = lever > 0 ? 1 : lever < 0 ? -1 : 0
        // A reading the other way counts like rest: opening the hand can flick the knuckles past
        // neutral for a frame. Held there past the lapse, it starts a run of its own.
        if let current = run, time - current.lastOff > Self.cruiseLapse { endRun() }
        if direction != 0, run == nil || run?.direction == direction {
            run = (direction, run?.since ?? time, time)
        }
        guard let run else { return }
        runSpeeds.append((time, pixels(forTravel: lever * Self.leverRate)))
        runSpeeds.removeAll { time - $0.time > Self.cruiseWindow + Self.cruiseSkip }
        cruiseArmed = time - run.since >= Self.cruiseAfter
    }

    /// The speed a cruise would run at now the lever has let go, in pixels per reference frame:
    /// the run's steady speed, if the run was long enough and was still going. Nil otherwise.
    private func cruiseSpeed() -> CGFloat? {
        guard cruiseArmed, let last = runSpeeds.last?.time else { return nil }
        func average(_ speeds: [CGFloat]) -> CGFloat { speeds.isEmpty ? 0 : speeds.reduce(0, +) / CGFloat(speeds.count) }
        let steady = average(runSpeeds.filter { last - $0.time >= Self.cruiseSkip }.map(\.speed))
        let ending = average(runSpeeds.filter { last - $0.time < Self.cruiseEnding }.map(\.speed))
        guard abs(steady * CGFloat(Self.referenceFrame)) >= Self.stopBelow, ending / steady >= Self.cruiseKeeps else { return nil }
        return steady * CGFloat(Self.referenceFrame)
    }

    private mutating func endRun() {
        run = nil
        runSpeeds.removeAll()
        cruiseArmed = false
    }

    /// The hand stopped scrolling. Start coasting if the last few frames were a flick.
    private mutating func release() {
        guard !recent.isEmpty else { return }
        let average = recent.reduce(0, +) / CGFloat(recent.count)
        recent.removeAll()
        velocity = abs(average) >= Self.startAbove ? average : 0
    }

    /// Natural scrolling: hand up means content moves up, which is a negative wheel delta.
    private func pixels(forTravel travel: CGFloat) -> CGFloat {
        -travel * Self.pixelsPerFrame * gain
    }

    /// Whole wheel pixels. A hand held still (or a lever at rest) posts nothing rather than empty
    /// wheel events.
    private static func wheel(_ pixels: CGFloat) -> Int32? {
        let step = Int32(pixels.rounded())
        return step == 0 ? nil : step
    }

    /// Whether this action ends a coasting scroll.
    private static func endsCoast(_ action: GestureRecognizer.Action) -> Bool {
        switch action {
        case .leftDown, .rightClick, .middleClick, .shortcut, .zoom, .switchDisplay: return true
        case .leftUp, .keyDown, .keyUp, .scrollTravel, .scrollLever: return false
        }
    }
}
