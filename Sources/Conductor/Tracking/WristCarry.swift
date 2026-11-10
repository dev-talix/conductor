import CoreGraphics
import Foundation

/// Keeps a hand usable while its wrist is out of view. A hand resting low in the picture loses its
/// wrist off the bottom edge first: in recorded logs the wrist's confidence fell under the cutoff
/// while the other twenty joints still read 0.7 to 0.9, and dropping the hand for that ended
/// control. The wrist is put back where it last sat relative to the index knuckle, with
/// confidence 0 so a log shows which wrists were carried.
///
/// Replayed over the same logs, a wrist carried this way is off by 3% of a hand length after ten
/// frames and 5.5% after a second. The error grows as the hand turns, so the carry runs out after
/// `longest` and the hand is dropped as before.
struct WristCarry {
    /// Seconds a wrist may be carried since it was last seen.
    static let longest: TimeInterval = 2

    /// Per hand: where the wrist sat from the index knuckle, and when it was last seen.
    private var remembered: [Chirality: (offset: CGVector, seen: TimeInterval)] = [:]

    /// The hands with missing wrists put back. A hand with no wrist and nothing fresh to carry is
    /// left out, and so are two hands Vision gave the same side, since their wrists can't be told apart.
    mutating func restore(_ hands: [HandPose], at time: TimeInterval) -> [HandPose] {
        let sides = hands.map(\.chirality)
        let shared = Set(sides.filter { side in sides.filter { $0 == side }.count > 1 })
        for side in shared { remembered[side] = nil }
        return hands.compactMap { hand in
            if let wrist = hand[.wrist] {
                if let knuckle = hand[.indexMCP], !shared.contains(hand.chirality) {
                    remembered[hand.chirality] = (CGVector(dx: wrist.x - knuckle.x, dy: wrist.y - knuckle.y), time)
                }
                return hand
            }
            guard let knuckle = hand[.indexMCP], let memory = remembered[hand.chirality],
                  time - memory.seen <= Self.longest else { return nil }
            var carried = hand
            carried.joints[.wrist] = CGPoint(x: knuckle.x + memory.offset.dx, y: knuckle.y + memory.offset.dy)
            carried.confidence[.wrist] = 0
            return carried
        }
    }
}
