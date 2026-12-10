import CoreGraphics

/// The 21 hand landmarks Vision reports, named so the gesture code reads like anatomy
/// instead of a lookup table.
enum HandJoint: CaseIterable, Hashable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip
}

enum Chirality {
    case left, right, unknown
}

/// One detected hand. Points are normalized to the camera frame with Vision's convention:
/// origin bottom-left, x right, y up. Nothing here is mirrored yet; that happens in ScreenMapper.
struct HandPose: Equatable {
    /// Baseline aspect ratio (640x480) against which the default gesture thresholds were tuned.
    static let baselineAspect: CGFloat = 4.0 / 3.0

    var joints: [HandJoint: CGPoint]
    var confidence: [HandJoint: Float]
    var chirality: Chirality
    /// Frame width / height from the capture buffer. Anatomical distances scale horizontal deltas
    /// by `frameAspect / baselineAspect`, keeping 4:3 metrics unchanged while removing the extra
    /// horizontal stretch on 16:9 webcams.
    var frameAspect: CGFloat = HandPose.baselineAspect

    subscript(_ joint: HandJoint) -> CGPoint? { joints[joint] }

    private var aspectRatioScaleX: CGFloat {
        frameAspect > 0 ? frameAspect / Self.baselineAspect : 1
    }

    /// Distance between two Vision-space points normalized to the 4:3 baseline geometry so a 16:9
    /// webcam produces the same anatomical ratios as a 4:3 webcam without shifting 4:3 thresholds.
    func anatomicalDistance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = (a.x - b.x) * aspectRatioScaleX
        let dy = a.y - b.y
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Distance from wrist to the index knuckle. Roughly constant for a given hand no matter
    /// how the fingers move, so it works as a scale reference that cancels out camera distance.
    var scale: CGFloat? {
        guard let wrist = self[.wrist], let mcp = self[.indexMCP] else { return nil }
        return anatomicalDistance(wrist, mcp)
    }

    /// Distance between two joints divided by hand scale. Returns nil when either joint is missing.
    func normalizedDistance(_ a: HandJoint, _ b: HandJoint) -> CGFloat? {
        guard let pa = self[a], let pb = self[b], let scale, scale > 0 else { return nil }
        return anatomicalDistance(pa, pb) / scale
    }

    /// The point the cursor follows: the index knuckle. Pinching, raising two fingers, and curling
    /// into a fist all move the fingertips, not the knuckle, so none of them drag the cursor.
    var pointer: CGPoint? { self[.indexMCP] }

    /// Index knuckle to little knuckle. Runs across the hand, so unlike `scale` it keeps its length
    /// when the fingers point at the camera.
    var palmWidth: CGFloat? {
        guard let index = self[.indexMCP], let little = self[.littleMCP] else { return nil }
        return anatomicalDistance(index, little)
    }

    /// How long a finger looks to the camera, knuckle to tip along its joints, in palm widths. A
    /// finger aimed straight at the lens looks short, and then its tip can sit on top of the thumb
    /// in the picture without touching it.
    func visibleLength(of tip: HandJoint) -> CGFloat? {
        guard let chain = Self.fingerChains[tip], let width = palmWidth, width > 0 else { return nil }
        let points = chain.compactMap { self[$0] }
        guard points.count == chain.count else { return nil }
        return zip(points, points.dropFirst()).reduce(0) { $0 + anatomicalDistance($1.0, $1.1) } / width
    }

    /// Cosine of the bend angle at the middle joint (PIP) in true isotropic physical coordinates:
    /// +1 is completely straight, 0 is a 90° bend, -1 is folded fully back onto the proximal bone.
    /// Invariant to camera aspect ratio and wrist visibility.
    func fingerFlexionCosine(mcp: HandJoint, pip: HandJoint, tip: HandJoint) -> CGFloat? {
        guard let a = self[mcp], let b = self[pip], let c = self[tip] else { return nil }
        let sx = frameAspect > 0 ? frameAspect : Self.baselineAspect
        let v1x = (b.x - a.x) * sx, v1y = b.y - a.y
        let v2x = (c.x - b.x) * sx, v2y = c.y - b.y
        let l1 = (v1x * v1x + v1y * v1y).squareRoot()
        let l2 = (v2x * v2x + v2y * v2y).squareRoot()
        guard l1 > 1e-5, l2 > 1e-5 else { return nil }
        return ((v1x * v2x + v1y * v2y) / (l1 * l2)).clamped(to: -1...1)
    }

    /// How far the index fingertip sits above its knuckle in the picture, in palm widths. Bending
    /// the finger changes it; moving the whole hand doesn't. Logged for tuning.
    var indexLift: CGFloat? {
        guard let tip = self[.indexTip], let knuckle = self[.indexMCP], let width = palmWidth, width > 0 else { return nil }
        return (tip.y - knuckle.y) / width
    }

    /// Palm width over hand scale at or above which the palm faces the camera enough to read the
    /// fingers' order. Face-on hands in recorded logs sit around 0.46; below 0.35 is the edge-on
    /// tenth. Nikhil's crossing hand sits at 0.35 to 0.43, and at 0.4 a third of his crosses
    /// were thrown out.
    static let facingCameraWidth: CGFloat = 0.35

    private static let fingerChains: [HandJoint: [HandJoint]] = [
        .indexTip: [.indexMCP, .indexPIP, .indexDIP, .indexTip],
        .middleTip: [.middleMCP, .middlePIP, .middleDIP, .middleTip],
        .ringTip: [.ringMCP, .ringPIP, .ringDIP, .ringTip],
        .littleTip: [.littleMCP, .littlePIP, .littleDIP, .littleTip],
    ]

    /// Palm center: average of wrist and the four finger knuckles. Used for scroll motion.
    var palmCenter: CGPoint? {
        let keys: [HandJoint] = [.wrist, .indexMCP, .middleMCP, .ringMCP, .littleMCP]
        let points = keys.compactMap { self[$0] }
        guard points.count == keys.count else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    /// Average of the four finger knuckles. Rocking the hand at the wrist moves it about twice as far
    /// as the palm center, so scroll mode measures from here.
    var knuckleCenter: CGPoint? {
        let keys: [HandJoint] = [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
        let points = keys.compactMap { self[$0] }
        guard points.count == keys.count else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / 4, y: sum.y / 4)
    }

    /// How far the index fingertip sits past the middle fingertip toward the little finger, in palm
    /// widths: positive with the fingers crossed, whichever finger is on top, negative side by side.
    /// Measured along the knuckle line, so it works for either hand at any roll. Nil when either
    /// finger is curled, since curled tips bunch up and swap places by accident, and when the palm
    /// is turned edge-on to the camera, where the fingertips line up one behind the other and
    /// jitter across each other.
    ///
    /// The finger underneath often loses its tip to Vision altogether (the crossing finger hides
    /// it), while its last joint is still found. Then the last joints stand in: they sit about
    /// halfway from where the fingers cross to the tips, so their offset is doubled.
    var fingerCross: CGFloat? { fingerCross(holding: false) }

    /// Once a cross has started, the last joints can support it even if visible tips jitter apart.
    /// They cannot start a cross while both tips are visible: ordinary touching fingers can put
    /// these joints past each other too.
    func fingerCross(holding: Bool, facingWidth: CGFloat = HandPose.facingCameraWidth) -> CGFloat? {
        guard let index = self[.indexMCP], let little = self[.littleMCP], let width = palmWidth, width > 0,
              let scale, width / scale >= facingWidth,
              !isCurled(.indexTip, .indexPIP), !isCurled(.middleTip, .middlePIP) else { return nil }
        // Unit vector from the little knuckle toward the index knuckle (aspect-corrected).
        let sx = aspectRatioScaleX
        let ax = ((index.x - little.x) * sx) / width, ay = (index.y - little.y) / width
        func offset(_ a: HandJoint, _ b: HandJoint) -> CGFloat? {
            guard let pa = self[a], let pb = self[b] else { return nil }
            return ((pb.x - pa.x) * sx * ax + (pb.y - pa.y) * ay) / width
        }
        let lastJoints = offset(.indexDIP, .middleDIP).map { $0 * 2 }
        if let tips = offset(.indexTip, .middleTip) {
            // Readable tips back in their normal order release the cross. Otherwise a brief
            // tip swap followed by overlapping last joints could latch it indefinitely.
            return holding && tips >= 0 ? max(tips, lastJoints ?? -.infinity) : tips
        }
        return lastJoints
    }

    /// True when all four fingers are straight and the thumb is out and away from the index finger.
    /// This is the "ready" pose: a flat, open hand. A curled typing hand or a pinch never matches.
    var isOpenHand: Bool { isOpenHand(thumbOut: Self.openHandThumbOut) }

    func isOpenHand(thumbOut minimumThumbOut: CGFloat) -> Bool {
        guard let wrist = self[.wrist] else { return false }
        let fingers: [(tip: HandJoint, pip: HandJoint)] = [
            (.indexTip, .indexPIP), (.middleTip, .middlePIP), (.ringTip, .ringPIP), (.littleTip, .littlePIP),
        ]
        for finger in fingers {
            guard let tip = self[finger.tip], let pip = self[finger.pip] else { return false }
            // A straight finger reaches clearly past its middle knuckle.
            if anatomicalDistance(tip, wrist) < anatomicalDistance(pip, wrist) * 1.1 { return false }
        }
        guard let thumbOut = normalizedDistance(.thumbTip, .indexMCP),
              let thumbToIndex = normalizedDistance(.thumbTip, .indexTip) else { return false }
        return thumbOut > minimumThumbOut && thumbToIndex > 0.6
    }

    /// All four fingers found and none of them curled, on a hand whose wrist the camera saw this
    /// frame. Looser than `isOpenHand` (the thumb can be anywhere, the fingers only have to be
    /// unfolded) but it can't be read off a partial hand, where a missing joint makes a finger
    /// "not curled". A cruise waits for it, to know a fist opened and didn't just stop reading.
    var fingersOpen: Bool {
        let fingers: [(HandJoint, HandJoint)] = [
            (.indexTip, .indexPIP), (.middleTip, .middlePIP), (.ringTip, .ringPIP), (.littleTip, .littlePIP),
        ]
        return (confidence[.wrist] ?? 0) > 0
            && fingers.allSatisfy { self[$0.0] != nil && self[$0.1] != nil && !isCurled($0.0, $0.1) }
    }

    /// Thumb tip to index knuckle, in hand scales, past which the thumb counts as out for the open
    /// hand. Nikhil's flat hand measures a median of 0.41 to 0.43 with a quarter of frames under
    /// 0.35. At 0.5 the ready pose passed one frame in five and taking control took up to 21
    /// seconds; at 0.4 it still failed every other frame, each one restarting the hold, and a
    /// take that should last half a second took 1 to 4. Replaying his sessions at 0.3 cut those
    /// waits to the time it takes to flatten the hand, and added no takes by a hand doing
    /// something else. Lower than 0.3 changed nothing more. A pinch is still ruled out by the
    /// thumb-to-index check, which is also what keeps a flat hand hanging at the side, thumb
    /// tucked along the fingers, from taking control.
    static let openHandThumbOut: CGFloat = 0.3

    /// Index and middle straight, ring and little curled: the "peace sign" used for swipes.
    var isTwoFingerPose: Bool {
        guard let wrist = self[.wrist] else { return false }
        func reach(_ tip: HandJoint, _ pip: HandJoint) -> CGFloat? {
            guard let t = self[tip], let p = self[pip] else { return nil }
            return anatomicalDistance(t, wrist) / max(anatomicalDistance(p, wrist), 0.0001)
        }
        guard let index = reach(.indexTip, .indexPIP), let middle = reach(.middleTip, .middlePIP),
              self[.ringTip] != nil, self[.ringPIP] != nil,
              self[.littleTip] != nil, self[.littlePIP] != nil else { return false }
        return index > 1.1 && middle > 1.1
            && isCurled(.ringTip, .ringPIP) && isCurled(.littleTip, .littlePIP)
    }

    /// True when index, middle, ring and little fingertips are all closer to the wrist than
    /// their own knuckles are, which only happens with curled fingers.
    var isFist: Bool {
        isCurled(.indexTip, .indexPIP) && othersCurled
    }

    /// Middle, ring and little curled: a pointing hand, whatever the index finger is doing.
    var othersCurled: Bool {
        isCurled(.middleTip, .middlePIP) && isCurled(.ringTip, .ringPIP) && isCurled(.littleTip, .littlePIP)
    }

    /// Index straight, the other three curled, and the thumb held out: the pointing sign. A relaxed
    /// pointing hand rests the thumb on the curled fingers, and that doesn't count, so hovering with
    /// one finger out can't fire whatever the sign is bound to.
    var isPointingSign: Bool { isPointingSign(thumbOut: Self.pointingThumbOut) }

    func isPointingSign(thumbOut minimumThumbOut: CGFloat) -> Bool {
        guard othersCurled, let wrist = self[.wrist], let tip = self[.indexTip], let pip = self[.indexPIP],
              anatomicalDistance(tip, wrist) > anatomicalDistance(pip, wrist) * 1.1,
              let thumbOut = normalizedDistance(.thumbTip, .indexMCP) else { return false }
        return thumbOut > minimumThumbOut
    }

    /// Thumb tip to index knuckle, in hand scales, past which the thumb counts as out for the sign.
    /// In Nikhil's logs a deliberate sign measured 0.50 to 0.56 and a relaxed pointing hand 0.24
    /// to 0.29, so 0.4 sits between them with room either side.
    static let pointingThumbOut: CGFloat = 0.4

    /// Index knuckle to tip, in palm widths, Vision axes: x toward the camera's right, y up.
    var indexVector: CGVector? {
        guard let tip = self[.indexTip], let knuckle = self[.indexMCP], let width = palmWidth, width > 0 else { return nil }
        return CGVector(dx: (tip.x - knuckle.x) * aspectRatioScaleX / width, dy: (tip.y - knuckle.y) / width)
    }

    private static let fingerMCP: [HandJoint: HandJoint] = [
        .indexTip: .indexMCP, .middleTip: .middleMCP, .ringTip: .ringMCP, .littleTip: .littleMCP,
    ]

    private func isCurled(_ tip: HandJoint, _ pip: HandJoint) -> Bool {
        if let wrist = self[.wrist], let t = self[tip], let p = self[pip],
           anatomicalDistance(t, wrist) < anatomicalDistance(p, wrist) {
            return true
        }
        // Fallback for hands tilted toward the camera (or with a carried wrist): a finger bent
        // past ~105° at its PIP joint in true isotropic space is curled even if foreshortening
        // pushes the tip slightly beyond the PIP-wrist radius.
        if let mcp = Self.fingerMCP[tip], let cosAngle = fingerFlexionCosine(mcp: mcp, pip: pip, tip: tip) {
            return cosAngle < -0.25
        }
        return false
    }
}

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
