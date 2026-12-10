import CoreGraphics
import Foundation

/// Computes a padded Vision `regionOfInterest` around tracked hands so higher-resolution frames
/// concentrate pixel density on the fingers while periodically scanning the full frame so a
/// newly entering second hand is never missed.
struct HandROI {
    static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Run a full-frame scan every Nth frame to catch a second hand entering view.
    static let fullScanInterval = 10
    /// Minimum normalized ROI dimensions so fast motions do not escape the crop in one frame.
    static let minimumSize: CGFloat = 0.42
    /// Padding added around the union of detected landmarks, in full-frame units.
    static let padding: CGFloat = 0.14
    /// If any landmark sits within this margin of the current crop edge, widen back to full frame.
    static let edgeMargin: CGFloat = 0.03

    private(set) var current = HandROI.fullFrame
    private var framesSinceFullScan = 0

    mutating func reset() {
        current = Self.fullFrame
        framesSinceFullScan = 0
    }

    /// Returns the ROI to pass to `VNDetectHumanHandPoseRequest.regionOfInterest` for this frame.
    mutating func nextRegion(enabled: Bool) -> CGRect {
        guard enabled else {
            reset()
            return Self.fullFrame
        }
        framesSinceFullScan += 1
        if framesSinceFullScan >= Self.fullScanInterval {
            framesSinceFullScan = 0
            current = Self.fullFrame
        }
        return current
    }

    /// Updates the next frame's ROI from full-frame landmarks observed on the current frame.
    mutating func observe(hands: [HandPose], usedRegion: CGRect, enabled: Bool) {
        guard enabled, !hands.isEmpty else {
            current = Self.fullFrame
            framesSinceFullScan = 0
            return
        }
        var minX: CGFloat = 1, maxX: CGFloat = 0, minY: CGFloat = 1, maxY: CGFloat = 0
        var hasPoint = false
        for hand in hands {
            for point in hand.joints.values {
                minX = min(minX, point.x); maxX = max(maxX, point.x)
                minY = min(minY, point.y); maxY = max(maxY, point.y)
                hasPoint = true
            }
        }
        guard hasPoint else {
            current = Self.fullFrame
            return
        }
        // If the hand is nearing the edge of a sub-crop, widen back to full frame next frame.
        if usedRegion != Self.fullFrame {
            let nearLeft = usedRegion.minX > 0 && minX - usedRegion.minX < Self.edgeMargin
            let nearRight = usedRegion.maxX < 1 && usedRegion.maxX - maxX < Self.edgeMargin
            let nearBottom = usedRegion.minY > 0 && minY - usedRegion.minY < Self.edgeMargin
            let nearTop = usedRegion.maxY < 1 && usedRegion.maxY - maxY < Self.edgeMargin
            if nearLeft || nearRight || nearBottom || nearTop {
                current = Self.fullFrame
                framesSinceFullScan = 0
                return
            }
        }
        var width = max(maxX - minX + 2 * Self.padding, Self.minimumSize)
        var height = max(maxY - minY + 2 * Self.padding, Self.minimumSize)
        if width >= 0.9 || height >= 0.9 {
            current = Self.fullFrame
            return
        }
        width = min(width, 1)
        height = min(height, 1)
        let cx = (minX + maxX) / 2
        let cy = (minY + maxY) / 2
        let x = (cx - width / 2).clamped(to: 0...(1 - width))
        let y = (cy - height / 2).clamped(to: 0...(1 - height))
        current = CGRect(x: x, y: y, width: width, height: height)
    }

    /// Maps a point normalized to `region` (Vision's ROI output) back to full-frame [0, 1] space.
    static func remap(_ point: CGPoint, from region: CGRect) -> CGPoint {
        guard region != fullFrame else { return point }
        return CGPoint(
            x: (region.minX + point.x * region.width).clamped(to: 0...1),
            y: (region.minY + point.y * region.height).clamped(to: 0...1)
        )
    }
}

/// Stabilizes hand identity and chirality across frames by joint spatial matching (palm center)
/// rather than trusting single-frame Vision chirality, which flickers during pinches and hand tilts.
struct HandIdentityTracker {
    /// Maximum normalized palm displacement between consecutive frames to keep the same track.
    static let maxMatchDistance: CGFloat = 0.25
    /// Penalty added to an assignment edge when Vision's current chirality disagrees with a track's
    /// established majority vote. Smaller than `unmatchedCost` so a single-frame chirality flicker on
    /// an isolated hand still stays on its own track, while keeping two nearby hands from swapping.
    static let chiralityMismatchPenalty: CGFloat = 0.10
    /// Cost assigned to leaving an observation unmatched (creating a new track), strictly above any
    /// valid match's maximum cost (`maxMatchDistance + chiralityMismatchPenalty`).
    private static let unmatchedCost: CGFloat = maxMatchDistance + chiralityMismatchPenalty + 0.05
    /// Tracks expire after this many seconds unseen.
    static let expireAfter: TimeInterval = 0.6
    /// Sliding window length for chirality majority voting.
    static let voteWindow = 7

    struct TrackedHand {
        var id: Int
        var pose: HandPose
    }

    private struct Track {
        var id: Int
        var anchor: CGPoint
        var lastSeen: TimeInterval
        var votes: [Chirality]
        var lockedChirality: Chirality
    }

    private var tracks: [Track] = []
    private var nextID = 1

    mutating func reset() {
        tracks.removeAll()
        nextID = 1
    }

    mutating func update(_ hands: [HandPose], at time: TimeInterval) -> [TrackedHand] {
        tracks.removeAll { time - $0.lastSeen > Self.expireAfter }
        guard !hands.isEmpty else { return [] }

        let anchors = hands.map(Self.anchor(of:))
        let anchoredIndices = anchors.indices.filter { anchors[$0] != nil }
        let assignment = Self.optimalAssignment(
            anchoredIndices: anchoredIndices, hands: hands, anchors: anchors, tracks: tracks
        )

        var result: [TrackedHand] = []
        result.reserveCapacity(hands.count)
        for (obsIndex, rawHand) in hands.enumerated() {
            var hand = rawHand
            guard let anchor = anchors[obsIndex] else {
                result.append(TrackedHand(id: 0, pose: hand))
                continue
            }
            if let trackIdx = assignment[obsIndex] {
                tracks[trackIdx].anchor = anchor
                tracks[trackIdx].lastSeen = time
                if hand.chirality != .unknown {
                    tracks[trackIdx].votes.append(hand.chirality)
                    if tracks[trackIdx].votes.count > Self.voteWindow {
                        tracks[trackIdx].votes.removeFirst()
                    }
                    tracks[trackIdx].lockedChirality = Self.majority(
                        tracks[trackIdx].votes, fallback: tracks[trackIdx].lockedChirality
                    )
                }
                hand.chirality = tracks[trackIdx].lockedChirality
                result.append(TrackedHand(id: tracks[trackIdx].id, pose: hand))
            } else {
                let id = nextID
                nextID += 1
                let votes = hand.chirality == .unknown ? [] : [hand.chirality]
                tracks.append(Track(id: id, anchor: anchor, lastSeen: time, votes: votes, lockedChirality: hand.chirality))
                result.append(TrackedHand(id: id, pose: hand))
            }
        }
        return result
    }

    /// Exact minimum-cost bipartite matching between observed hands and active tracks. Vision caps
    /// hand count at 2 (and tracks expire after 0.6 s), so enumerating all valid pairings is tiny,
    /// deterministic, and completely independent of observation ordering.
    private static func optimalAssignment(
        anchoredIndices: [Int], hands: [HandPose], anchors: [CGPoint?], tracks: [Track]
    ) -> [Int: Int] {
        guard !anchoredIndices.isEmpty, !tracks.isEmpty else { return [:] }
        var bestCost: CGFloat = .infinity
        var bestMatchCount = -1
        var bestMapping: [Int: Int] = [:]
        var usedTracks = Array(repeating: false, count: tracks.count)
        var currentMapping: [Int: Int] = [:]

        func search(_ depth: Int, _ cost: CGFloat, _ matched: Int) {
            if cost > bestCost + 1e-9 { return }
            if depth == anchoredIndices.count {
                if cost + 1e-9 < bestCost || (abs(cost - bestCost) <= 1e-9 && matched > bestMatchCount) {
                    bestCost = cost
                    bestMatchCount = matched
                    bestMapping = currentMapping
                }
                return
            }
            let obsIdx = anchoredIndices[depth]
            guard let anchor = anchors[obsIdx] else {
                search(depth + 1, cost, matched)
                return
            }
            let obsChirality = hands[obsIdx].chirality
            for (trackIdx, track) in tracks.enumerated() where !usedTracks[trackIdx] {
                let dist = anchor.distance(to: track.anchor)
                guard dist < Self.maxMatchDistance else { continue }
                let mismatch = obsChirality != .unknown && track.lockedChirality != .unknown
                    && obsChirality != track.lockedChirality
                let edgeCost = dist + (mismatch ? Self.chiralityMismatchPenalty : 0)
                usedTracks[trackIdx] = true
                currentMapping[obsIdx] = trackIdx
                search(depth + 1, cost + edgeCost, matched + 1)
                currentMapping.removeValue(forKey: obsIdx)
                usedTracks[trackIdx] = false
            }
            // Also consider leaving this observation unmatched (starts a fresh track).
            search(depth + 1, cost + Self.unmatchedCost, matched)
        }

        search(0, 0, 0)
        return bestMapping
    }

    private static func anchor(of hand: HandPose) -> CGPoint? {
        hand.knuckleCenter ?? hand.palmCenter ?? hand[.indexMCP] ?? hand[.wrist]
    }

    private static func majority(_ votes: [Chirality], fallback: Chirality) -> Chirality {
        let left = votes.filter { $0 == .left }.count
        let right = votes.filter { $0 == .right }.count
        if left > right { return .left }
        if right > left { return .right }
        return fallback
    }
}

/// Applies lightweight confidence-weighted smoothing to hand joints before gesture recognition,
/// carries briefly occluded fingertips relative to their finger knuckle for up to 2 frames, and
/// stabilizes the index-knuckle pointer using the rigid multi-knuckle palm cluster.
struct JointSmoother {
    /// Maximum frames a missing fingertip/joint may be carried from its parent knuckle.
    static let maxCarryFrames = 2
    /// Confidence assigned to a carried occluded joint (low but above zero so logs distinguish it).
    static let carriedConfidence: Float = 0.15
    /// Smoothing cutoff for joint coordinates: high enough to add minimal lag on pinches while
    /// removing single-frame Vision micro-jitter.
    static let jointMinCutoff = 4.5
    static let jointBeta = 35.0
    /// Time after which a vanished hand's smoother state is dropped.
    static let expireAfter: TimeInterval = 0.6

    private static let fingerParent: [HandJoint: HandJoint] = [
        .thumbIP: .thumbMP, .thumbTip: .thumbMP,
        .indexPIP: .indexMCP, .indexDIP: .indexMCP, .indexTip: .indexMCP,
        .middlePIP: .middleMCP, .middleDIP: .middleMCP, .middleTip: .middleMCP,
        .ringPIP: .ringMCP, .ringDIP: .ringMCP, .ringTip: .ringMCP,
        .littlePIP: .littleMCP, .littleDIP: .littleMCP, .littleTip: .littleMCP,
    ]

    private struct JointState {
        var filter: PointFilter
        var lastPoint: CGPoint
        var offsetFromParent: CGVector?
        var missedFrames = 0
    }

    private struct HandState {
        var joints: [HandJoint: JointState] = [:]
        /// Rigid offset from the 3-knuckle centroid (index/middle/ring MCP) to indexMCP so the
        /// stabilized pointer stays aligned with indexMCP without shifting calibration coordinates.
        var indexOffsetFromCluster: CGVector?
        var lastSeen: TimeInterval = 0
    }

    private var hands: [Int: HandState] = [:]

    mutating func reset() {
        hands.removeAll()
    }

    mutating func smooth(_ tracked: [HandIdentityTracker.TrackedHand], at time: TimeInterval) -> [HandIdentityTracker.TrackedHand] {
        hands = hands.filter { time - $0.value.lastSeen <= Self.expireAfter }
        return tracked.map { item in
            guard item.id > 0 else { return item }
            var state = hands[item.id] ?? HandState()
            state.lastSeen = time
            var output = item.pose

            // Pass 1: Smooth every observed joint with a fast confidence-weighted One Euro filter.
            for joint in HandJoint.allCases {
                if let raw = item.pose.joints[joint] {
                    var js = state.joints[joint] ?? JointState(
                        filter: PointFilter(minCutoff: Self.jointMinCutoff, beta: Self.jointBeta),
                        lastPoint: raw
                    )
                    let conf = item.pose.confidence[joint] ?? 1.0
                    let filtered = js.filter.filter(raw, at: time)
                    let weight = CGFloat(min(1.0, max(0.45, Double(conf) / 0.7)))
                    let smoothed = CGPoint(
                        x: js.lastPoint.x + (filtered.x - js.lastPoint.x) * weight,
                        y: js.lastPoint.y + (filtered.y - js.lastPoint.y) * weight
                    )
                    js.lastPoint = smoothed
                    js.missedFrames = 0
                    state.joints[joint] = js
                    output.joints[joint] = smoothed
                } else if Self.fingerParent[joint] == nil {
                    // Non-finger joints (wrist, palm MCPs) are never carried by JointSmoother.
                    state.joints[joint] = nil
                }
            }

            // Pass 2: Stabilize indexMCP using the rigid 3-knuckle palm cluster (index + middle + ring MCP)
            // while preserving indexMCP's exact calibration origin.
            if let idx = output.joints[.indexMCP], let mid = output.joints[.middleMCP], let ring = output.joints[.ringMCP] {
                let cluster = CGPoint(x: (idx.x + mid.x + ring.x) / 3, y: (idx.y + mid.y + ring.y) / 3)
                let observedOffset = CGVector(dx: idx.x - cluster.x, dy: idx.y - cluster.y)
                if let prevOffset = state.indexOffsetFromCluster {
                    let alpha: CGFloat = 0.2
                    let nextOffset = CGVector(
                        dx: prevOffset.dx + (observedOffset.dx - prevOffset.dx) * alpha,
                        dy: prevOffset.dy + (observedOffset.dy - prevOffset.dy) * alpha
                    )
                    state.indexOffsetFromCluster = nextOffset
                    let rigid = CGPoint(x: cluster.x + nextOffset.dx, y: cluster.y + nextOffset.dy)
                    let stabilized = CGPoint(x: (idx.x + rigid.x) * 0.5, y: (idx.y + rigid.y) * 0.5)
                    output.joints[.indexMCP] = stabilized
                    state.joints[.indexMCP]?.lastPoint = stabilized
                } else {
                    state.indexOffsetFromCluster = observedOffset
                }
            }

            // Pass 3: Save and restore occluded finger-joint offsets against the FINAL smoothed
            // parent knuckle positions so rigid hand translation never introduces an offset jump.
            for (joint, parent) in Self.fingerParent {
                if let smoothed = output.joints[joint], var js = state.joints[joint] {
                    if let parentPos = output.joints[parent] {
                        js.offsetFromParent = CGVector(dx: smoothed.x - parentPos.x, dy: smoothed.y - parentPos.y)
                    }
                    state.joints[joint] = js
                } else if var js = state.joints[joint],
                          let parentPos = output.joints[parent],
                          let offset = js.offsetFromParent,
                          js.missedFrames < Self.maxCarryFrames {
                    js.missedFrames += 1
                    let carried = CGPoint(x: parentPos.x + offset.dx, y: parentPos.y + offset.dy)
                    js.lastPoint = carried
                    state.joints[joint] = js
                    output.joints[joint] = carried
                    output.confidence[joint] = Self.carriedConfidence
                } else if state.joints[joint] != nil {
                    state.joints[joint] = nil
                }
            }

            hands[item.id] = state
            return HandIdentityTracker.TrackedHand(id: item.id, pose: output)
        }
    }
}
