import XCTest
@testable import Conductor

final class WristCarryTests: XCTestCase {
    private func withoutWrist(_ hand: HandPose) -> HandPose {
        var hand = hand
        hand.joints[.wrist] = nil
        hand.confidence[.wrist] = nil
        return hand
    }

    func testAMissingWristIsPutBackWhereItSatFromTheIndexKnuckle() throws {
        var carry = WristCarry()
        let seen = PoseFixtures.openHand()
        XCTAssertEqual(carry.restore([seen], at: 0), [seen])
        // The hand has moved down and to the side since, and the wrist has left the picture.
        let moved = PoseFixtures.openHand(at: CGPoint(x: 0.6, y: 0.1))
        let restored = try XCTUnwrap(carry.restore([withoutWrist(moved)], at: 0.5).first)
        XCTAssertEqual(restored[.wrist]!.x, 0.6, accuracy: 0.0001)
        XCTAssertEqual(restored[.wrist]!.y, 0.1, accuracy: 0.0001)
        XCTAssertEqual(restored.confidence[.wrist], 0)
        XCTAssertEqual(restored.scale!, seen.scale!, accuracy: 0.0001)
        XCTAssertTrue(restored.isOpenHand)
    }

    func testAHandThatNeverShowedAWristIsLeftOut() {
        var carry = WristCarry()
        XCTAssertEqual(carry.restore([withoutWrist(PoseFixtures.openHand())], at: 0), [])
    }

    func testTheCarryRunsOut() {
        var carry = WristCarry()
        _ = carry.restore([PoseFixtures.openHand()], at: 0)
        let lost = withoutWrist(PoseFixtures.openHand())
        XCTAssertEqual(carry.restore([lost], at: WristCarry.longest).count, 1)
        XCTAssertEqual(carry.restore([lost], at: WristCarry.longest + 0.1), [])
    }

    func testSeeingTheWristAgainStartsTheClockOver() {
        var carry = WristCarry()
        _ = carry.restore([PoseFixtures.openHand()], at: 0)
        _ = carry.restore([PoseFixtures.openHand()], at: 1.9)
        XCTAssertEqual(carry.restore([withoutWrist(PoseFixtures.openHand())], at: 3.5).count, 1)
    }

    func testEachHandCarriesItsOwnWrist() throws {
        var carry = WristCarry()
        let right = PoseFixtures.openHand(at: CGPoint(x: 0.3, y: 0.3))
        var left = HandSignView.flipped(PoseFixtures.openHand(at: CGPoint(x: 0.3, y: 0.3)))
        left.chirality = .left
        _ = carry.restore([right, left], at: 0)
        let restored = carry.restore([withoutWrist(right), withoutWrist(left)], at: 0.1)
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored[0][.wrist]!.x, right[.wrist]!.x, accuracy: 0.0001)
        XCTAssertEqual(restored[1][.wrist]!.x, left[.wrist]!.x, accuracy: 0.0001)
        // The left hand's wrist is unknown to a right hand that has none remembered.
        var fresh = WristCarry()
        _ = fresh.restore([left], at: 0)
        XCTAssertEqual(fresh.restore([withoutWrist(right)], at: 0.1), [])
    }

    func testTwoHandsOnTheSameSideAreNotCarried() {
        var carry = WristCarry()
        let near = PoseFixtures.openHand(at: CGPoint(x: 0.3, y: 0.3))
        let far = PoseFixtures.openHand(at: CGPoint(x: 0.7, y: 0.3))
        XCTAssertEqual(carry.restore([near, far], at: 0).count, 2)
        // Which remembered wrist belongs to which hand can't be known.
        XCTAssertEqual(carry.restore([withoutWrist(near), far], at: 0.1), [far])
    }

    func testAHandWithItsWristIsNeverChanged() {
        var carry = WristCarry()
        var noKnuckle = PoseFixtures.openHand()
        noKnuckle.joints[.indexMCP] = nil
        XCTAssertEqual(carry.restore([noKnuckle], at: 0), [noKnuckle])
    }
}
