import XCTest
@testable import Conductor

final class TrackingThresholdsTests: XCTestCase {
    func testDefaultsMatchHistoricalConstants() {
        let t = TrackingThresholds()
        XCTAssertEqual(CGFloat(t.openHandThumbOut), HandPose.openHandThumbOut)
        XCTAssertEqual(CGFloat(t.pointingThumbOut), HandPose.pointingThumbOut)
        XCTAssertEqual(CGFloat(t.facingCameraWidth), HandPose.facingCameraWidth)
        XCTAssertEqual(CGFloat(t.referenceHandScale), FramePipeline.referenceHandScale)
        XCTAssertEqual(t.crossEngage, 0.3)
        XCTAssertEqual(t.crossRelease, 0.15)
        XCTAssertTrue(t.perFingerPinch.isEmpty)
    }

    func testNormalizationClampsOutOfRangeValuesAndEnforcesGaps() {
        var t = TrackingThresholds()
        t.openHandThumbOut = 0.01
        t.crossEngage = 0.2
        t.crossRelease = 0.25
        t.twoHandPinchEngage = 0.6
        t.twoHandPinchRelease = 0.62
        t.perFingerPinch[Trigger.ringPinch.rawValue] = TrackingThresholds.FingerPinch(engage: 0.45, release: 0.48)

        let n = t.normalized()
        XCTAssertEqual(n.openHandThumbOut, 0.15)
        XCTAssertLessThanOrEqual(n.crossRelease, n.crossEngage - 0.05 + 1e-9)
        XCTAssertGreaterThanOrEqual(n.twoHandPinchRelease, n.twoHandPinchEngage + 0.1 - 1e-9)
        let ring = n.perFingerPinch[Trigger.ringPinch.rawValue]
        XCTAssertNotNil(ring)
        XCTAssertGreaterThanOrEqual((ring?.release ?? 0) - (ring?.engage ?? 0), Settings.minimumPinchGap - 1e-9)
    }

    func testPerFingerPinchOverrideAffectsOnlyThatFingerInRecognizer() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.setPinchEngage(0.35)
        settings.setPinchRelease(0.55)
        // Give ring finger a wider engage threshold without loosening index finger.
        settings.thresholds.setFingerPinch(.ringPinch, engage: 0.52, release: 0.72)
        settings.gestureMap[.ringPinch] = .middleClick

        var config = GestureRecognizer.Config(settings)
        config.pinchHold = 0
        XCTAssertEqual(config.effectivePinchEngage(for: .indexPinch), 0.35, accuracy: 1e-6)
        XCTAssertEqual(config.effectivePinchEngage(for: .ringPinch), 0.52, accuracy: 1e-6)
        XCTAssertEqual(config.effectivePinchRelease(for: .ringPinch), 0.72, accuracy: 1e-6)

        var recognizer = GestureRecognizer(config: config, map: settings.gestureMap)
        _ = recognizer.update(hands: [PoseFixtures.openHand()], at: 0)
        // Ring fingertip at ~0.45 hand scales: wouldn't engage at global 0.35, DOES engage at override 0.52.
        var pose = PoseFixtures.openHand()
        let thumb = pose[.thumbTip]!
        let scale = pose.scale!
        pose.joints[.ringTip] = CGPoint(x: thumb.x + scale * 0.44, y: thumb.y)
        let out = recognizer.update(hands: [pose], at: 0.05)
        XCTAssertTrue(out.actions.contains(.middleClick))
    }

    func testSettingsDecodesPreThresholdsBlobCleanly() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as? [String: Any])
        json["thresholds"] = nil
        let decoded = try XCTUnwrap(Settings(stored: JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(decoded.thresholds, TrackingThresholds())
    }
}
