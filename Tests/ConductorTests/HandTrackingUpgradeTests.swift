import AVFoundation
import CoreGraphics
import XCTest
@testable import Conductor

final class HandTrackingUpgradeTests: XCTestCase {
    func testWidescreen16x9HandMatches4x3AnatomicalRatios() {
        // Same physical hand seen in 4:3 vs 16:9 (horizontal span in [0,1] shrinks by (4/3)/(16/9) = 0.75).
        let hand4x3 = PoseFixtures.openHand()
        var hand16x9 = hand4x3
        hand16x9.frameAspect = 16.0 / 9.0
        for (joint, pt) in hand4x3.joints {
            hand16x9.joints[joint] = CGPoint(x: 0.5 + (pt.x - 0.5) * 0.75, y: pt.y)
        }
        XCTAssertEqual(hand16x9.scale!, hand4x3.scale!, accuracy: 1e-5)
        XCTAssertEqual(hand16x9.palmWidth!, hand4x3.palmWidth!, accuracy: 1e-5)
        XCTAssertEqual(hand16x9.normalizedDistance(.thumbTip, .indexTip)!,
                       hand4x3.normalizedDistance(.thumbTip, .indexTip)!, accuracy: 1e-5)
        XCTAssertEqual(hand16x9.normalizedDistance(.thumbTip, .indexMCP)!,
                       hand4x3.normalizedDistance(.thumbTip, .indexMCP)!, accuracy: 1e-5)
        XCTAssertEqual(hand16x9.isOpenHand, hand4x3.isOpenHand)
    }

    func testFingerFlexionCosineIsAspectInvariantAndDetectsBentFingers() {
        // Physical 90° bend: MCP -> PIP goes vertically (+0.1 y), PIP -> TIP goes horizontally (+0.1 physical x).
        // On a 16:9 frame, +0.1 physical x equals +0.1 / (16/9) normalized x.
        var hand = HandPose(joints: [
            .indexMCP: CGPoint(x: 0.5, y: 0.4),
            .indexPIP: CGPoint(x: 0.5, y: 0.5),
            .indexTip: CGPoint(x: 0.5 + 0.1 / (16.0 / 9.0), y: 0.5),
        ], confidence: [:], chirality: .right, frameAspect: 16.0 / 9.0)
        XCTAssertEqual(hand.fingerFlexionCosine(mcp: .indexMCP, pip: .indexPIP, tip: .indexTip)!, 0, accuracy: 1e-4)

        // Straight finger -> cosine ~ +1.
        hand.joints[.indexTip] = CGPoint(x: 0.5, y: 0.6)
        XCTAssertEqual(hand.fingerFlexionCosine(mcp: .indexMCP, pip: .indexPIP, tip: .indexTip)!, 1, accuracy: 1e-4)

        // Sharply folded finger without wrist -> triggers tilted-hand curl fallback in isFist.
        var folded = PoseFixtures.fist()
        folded.joints[.wrist] = nil
        folded.joints[.indexTip] = CGPoint(x: folded[.indexMCP]!.x, y: folded[.indexMCP]!.y)
        XCTAssertLessThan(folded.fingerFlexionCosine(mcp: .indexMCP, pip: .indexPIP, tip: .indexTip)!, -0.25)
    }

    func testIsTwoFingerPoseUsesFlexionFallbackForTiltedCurledFingers() {
        // Straight index & middle, ring & little folded sharply back (> 105°, cos < -0.25) while
        // foreshortening leaves tips slightly further from the wrist than their PIPs.
        var pose = PoseFixtures.twoFingers()
        let wrist = pose[.wrist]!
        for (mcp, pip, tip) in [(HandJoint.ringMCP, HandJoint.ringPIP, HandJoint.ringTip),
                                (HandJoint.littleMCP, HandJoint.littlePIP, HandJoint.littleTip)] {
            let m = pose[mcp]!
            let p = CGPoint(x: m.x, y: m.y + 0.08)
            // Bend sharply back toward MCP with a horizontal offset so tip-to-wrist slightly exceeds pip-to-wrist.
            let t = CGPoint(x: m.x + 0.09, y: m.y + 0.04)
            pose.joints[pip] = p
            pose.joints[tip] = t
            XCTAssertGreaterThan(pose.anatomicalDistance(t, wrist), pose.anatomicalDistance(p, wrist),
                                 "setup requires wrist distance alone to miss curl")
            XCTAssertLessThan(pose.fingerFlexionCosine(mcp: mcp, pip: pip, tip: tip)!, -0.25)
        }
        XCTAssertTrue(pose.isTwoFingerPose)
    }

    func testControlBoxUsesDynamicFrameAspect() {
        let display = CGRect(x: 0, y: 0, width: 1600, height: 900)
        let box4x3 = ControlBox.layout(ControlBox.Input(
            width: 0.5, height: 0.5, offsetY: 0, matchShape: true,
            target: display, cameraX: 800, cameraDisplay: display, frameAspect: 4.0 / 3.0))
        let box16x9 = ControlBox.layout(ControlBox.Input(
            width: 0.5, height: 0.5, offsetY: 0, matchShape: true,
            target: display, cameraX: 800, cameraDisplay: display, frameAspect: 16.0 / 9.0))
        XCTAssertGreaterThan(box16x9.height, box4x3.height,
                             "16:9 frame matching a 16:9 screen needs a taller fraction of frame height than 4:3")
    }

    func testHandROIRemapsCropToFullFrameWidensNearEdgeAndRescansPeriodically() {
        let region = CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.5)
        let full = HandROI.remap(CGPoint(x: 0.5, y: 0.5), from: region)
        XCTAssertEqual(full.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(full.y, 0.45, accuracy: 1e-6)

        var roi = HandROI()
        let first = roi.nextRegion(enabled: true)
        XCTAssertEqual(first, HandROI.fullFrame)
        let centerHand = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        roi.observe(hands: [centerHand], usedRegion: first, enabled: true)
        let cropped = roi.nextRegion(enabled: true)
        XCTAssertNotEqual(cropped, HandROI.fullFrame, "ROI should focus around tracked hand")
        XCTAssertTrue(cropped.contains(centerHand[.indexMCP]!))

        // Hand moving close to the crop edge widens back to full frame.
        let edgeHand = PoseFixtures.openHand(at: CGPoint(x: cropped.minX + 0.005, y: cropped.midY))
        roi.observe(hands: [edgeHand], usedRegion: cropped, enabled: true)
        XCTAssertEqual(roi.current, HandROI.fullFrame)

        // Periodic full scan triggers at fullScanInterval even while centered.
        roi.observe(hands: [centerHand], usedRegion: HandROI.fullFrame, enabled: true)
        var sawFullScan = false
        for _ in 0..<HandROI.fullScanInterval {
            if roi.nextRegion(enabled: true) == HandROI.fullFrame { sawFullScan = true }
            roi.observe(hands: [centerHand], usedRegion: roi.current, enabled: true)
        }
        XCTAssertTrue(sawFullScan)
    }

    func testHandIdentityTrackerSmoothsSingleFrameChiralityFlicker() {
        var tracker = HandIdentityTracker()
        let right = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        for i in 0..<4 {
            let out = tracker.update([right], at: Double(i) * 0.03)
            XCTAssertEqual(out.first?.pose.chirality, .right)
        }
        // Single-frame chirality misread to .left at same palm position stays locked to .right.
        var flickered = right
        flickered.chirality = .left
        let stabilized = tracker.update([flickered], at: 0.15)
        XCTAssertEqual(stabilized.first?.pose.chirality, .right)
    }

    func testHandIdentityTrackerJointMatchingIsOrderIndependentAndPreservesTrackKeyedWrists() {
        func run(reversedNextFrame: Bool) -> (rightSide: Chirality?, leftSide: Chirality?, restoredRightWristY: CGFloat?) {
            var identity = HandIdentityTracker()
            var wrists = WristCarry()
            var right0 = PoseFixtures.openHand(at: CGPoint(x: 0.40, y: 0.50))
            right0.chirality = .right
            right0.joints[.wrist] = CGPoint(x: 0.40, y: 0.25)

            var left0 = PoseFixtures.openHand(at: CGPoint(x: 0.60, y: 0.50))
            left0.chirality = .left
            left0.joints[.wrist] = CGPoint(x: 0.60, y: 0.35)

            for i in 0..<7 {
                let t = Double(i) * 0.03
                let tracked = identity.update([right0, left0], at: t)
                _ = wrists.restore(tracked, at: t)
            }

            // Fast sideways move: right hand moves +0.12 (x=0.52, closer to left's old anchor 0.60
            // than to its own 0.40) and loses its wrist; left hand moves +0.02 (x=0.62).
            var right1 = PoseFixtures.openHand(at: CGPoint(x: 0.52, y: 0.50))
            right1.chirality = .right
            right1.joints[.wrist] = nil
            right1.confidence[.wrist] = nil

            var left1 = PoseFixtures.openHand(at: CGPoint(x: 0.62, y: 0.50))
            left1.chirality = .left
            left1.joints[.wrist] = CGPoint(x: 0.62, y: 0.35)

            let pair = reversedNextFrame ? [left1, right1] : [right1, left1]
            let tracked = identity.update(pair, at: 0.24)
            let restored = wrists.restore(tracked, at: 0.24)
            let rightOut = restored.first { abs(($0[.indexMCP]?.x ?? 0) - right1[.indexMCP]!.x) < 0.01 }
            let leftOut = restored.first { abs(($0[.indexMCP]?.x ?? 0) - left1[.indexMCP]!.x) < 0.01 }
            return (rightOut?.chirality, leftOut?.chirality, rightOut?[.wrist]?.y)
        }

        let forward = run(reversedNextFrame: false)
        let reversed = run(reversedNextFrame: true)
        XCTAssertEqual(forward.rightSide, .right)
        XCTAssertEqual(forward.leftSide, .left)
        XCTAssertEqual(reversed.rightSide, .right)
        XCTAssertEqual(reversed.leftSide, .left)
        XCTAssertEqual(forward.restoredRightWristY ?? -1, 0.25, accuracy: 0.005)
        XCTAssertEqual(reversed.restoredRightWristY ?? -1, 0.25, accuracy: 0.005)
    }

    func testJointSmootherCarriesBrieflyOccludedFingertipForTwoFrames() {
        var identity = HandIdentityTracker()
        var smoother = JointSmoother()
        let open = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        let t0 = identity.update([open], at: 0.0)
        _ = smoother.smooth(t0, at: 0.0)

        // Occlude indexTip for 3 consecutive frames.
        var occluded = open
        occluded.joints[.indexTip] = nil
        occluded.confidence[.indexTip] = nil

        let f1 = smoother.smooth(identity.update([occluded], at: 0.03), at: 0.03).map(\.pose)
        XCTAssertNotNil(f1.first?.joints[.indexTip], "frame 1 occlusion must carry fingertip")
        XCTAssertEqual(f1.first?.confidence[.indexTip], JointSmoother.carriedConfidence)

        let f2 = smoother.smooth(identity.update([occluded], at: 0.06), at: 0.06).map(\.pose)
        XCTAssertNotNil(f2.first?.joints[.indexTip], "frame 2 occlusion must carry fingertip")

        let f3 = smoother.smooth(identity.update([occluded], at: 0.09), at: 0.09).map(\.pose)
        XCTAssertNil(f3.first?.joints[.indexTip], "frame 3 drops carry once maxCarryFrames is exceeded")
    }

    func testJointSmootherPreservesTipOffsetDuringRigidTranslationAndOcclusion() {
        var identity = HandIdentityTracker()
        var smoother = JointSmoother()
        var lastVisibleOffsetX: CGFloat = 0
        var lastVisibleOffsetY: CGFloat = 0

        // Translate a rigid hand sideways over 6 frames.
        for i in 0..<6 {
            let t = Double(i) * 0.033
            let hand = PoseFixtures.openHand(at: CGPoint(x: 0.30 + CGFloat(i) * 0.04, y: 0.5))
            let out = smoother.smooth(identity.update([hand], at: t), at: t).first!.pose
            lastVisibleOffsetX = out[.indexTip]!.x - out[.indexMCP]!.x
            lastVisibleOffsetY = out[.indexTip]!.y - out[.indexMCP]!.y
        }

        // Hide indexTip while continuing the same rigid translation.
        var occluded = PoseFixtures.openHand(at: CGPoint(x: 0.30 + 6 * 0.04, y: 0.5))
        occluded.joints[.indexTip] = nil
        occluded.confidence[.indexTip] = nil
        let carried = smoother.smooth(identity.update([occluded], at: 6 * 0.033), at: 6 * 0.033).first!.pose
        let carriedOffsetX = carried[.indexTip]!.x - carried[.indexMCP]!.x
        let carriedOffsetY = carried[.indexTip]!.y - carried[.indexMCP]!.y
        XCTAssertEqual(carriedOffsetX, lastVisibleOffsetX, accuracy: 1e-6)
        XCTAssertEqual(carriedOffsetY, lastVisibleOffsetY, accuracy: 1e-6)
    }

    func testGestureCheckApplyFitsHysteresisInsideMeasuredGapAndKeepsGlobalsUnchanged() {
        func phase(_ low: Double, _ median: Double, _ high: Double) -> GestureCheck.Phase {
            GestureCheck.Phase(frames: 60, seen: 60, readable: 60, recognized: 60, hits: 60,
                               low: low, median: median, high: high, peak: high)
        }
        let report = GestureCheck.Report(date: Date(), results: [
            GestureCheck.Result(id: "right-readyPose", hand: "Right hand", title: "Open hand", kind: "value",
                                threshold: 0.3, made: phase(0.45, 0.50, 0.55), rest: phase(0.20, 0.25, 0.31),
                                verdict: .clear, suggestedThreshold: 0.38),
            // Exact edge case: made=0.31, rest=0.57 -> release MUST stay strictly below 0.57 so pinch re-arms.
            GestureCheck.Result(id: "right-indexPinch", hand: "Right hand", title: "Index pinch", kind: "value",
                                threshold: 0.35, made: phase(0.22, 0.27, 0.31), rest: phase(0.57, 0.65, 0.72),
                                verdict: .clear, suggestedThreshold: 0.44),
            // Too-narrow gap (0.44 - 0.35 = 0.09 < minimumPinchGap) must be skipped.
            GestureCheck.Result(id: "right-ringPinch", hand: "Right hand", title: "Ring pinch", kind: "value",
                                threshold: 0.35, made: phase(0.30, 0.33, 0.35), rest: phase(0.44, 0.48, 0.52),
                                verdict: .weak, suggestedThreshold: 0.395),
            GestureCheck.Result(id: "left-indexPinch", hand: "Left hand", title: "Index pinch", kind: "value",
                                threshold: 0.35, made: phase(0.15, 0.20, 0.25), rest: phase(0.75, 0.80, 0.85),
                                verdict: .clear, suggestedThreshold: 0.50),
            GestureCheck.Result(id: "right-crossedFingers", hand: "Right hand", title: "Crossed", kind: "value",
                                threshold: 0.3, made: phase(0.38, 0.44, 0.50), rest: phase(-0.10, 0.02, 0.08),
                                verdict: .clear, suggestedThreshold: 0.23),
            GestureCheck.Result(id: "right-swipe", hand: "Right hand", title: "Swipe", kind: "peak",
                                threshold: 0.035, made: phase(0.05, 0.06, 0.08), rest: phase(0.0, 0.005, 0.01),
                                verdict: .clear, suggestedThreshold: 0.045),
            GestureCheck.Result(id: "right-indexPoint", hand: "Right hand", title: "Point", kind: "value",
                                threshold: 0.4, made: phase(0.50, 0.56, 0.62), rest: phase(0.24, 0.28, 0.34),
                                verdict: .clear, suggestedThreshold: 0.46),
            GestureCheck.Result(id: "both-twoHandPinch", hand: "Both hands", title: "Both", kind: "value",
                                threshold: 0.5, made: phase(0.25, 0.30, 0.35), rest: phase(0.70, 0.78, 0.85),
                                verdict: .clear, suggestedThreshold: 0.525),
            GestureCheck.Result(id: "right-middlePinch", hand: "Right hand", title: "Middle", kind: "value",
                                threshold: 0.35, made: phase(0.20, 0.22, 0.25), rest: phase(0.65, 0.70, 0.75),
                                verdict: .unseen, suggestedThreshold: 0.45),
        ])

        var settings = Settings()
        settings.mainHand = .right
        let count = GestureCheck.apply(report, to: &settings)
        XCTAssertEqual(count, 6, "unseen middle pinch and too-narrow ring pinch must be skipped")

        // Global pinch defaults stay untouched so unmeasured fingers aren't altered and Reset clears all overrides.
        XCTAssertEqual(settings.pinchEngage, Settings().pinchEngage, accuracy: 1e-6)
        XCTAssertEqual(settings.pinchRelease, Settings().pinchRelease, accuracy: 1e-6)
        XCTAssertNil(settings.thresholds.perFingerPinch[Trigger.middlePinch.rawValue])
        XCTAssertNil(settings.thresholds.perFingerPinch[Trigger.ringPinch.rawValue])

        let indexBand = try! XCTUnwrap(settings.thresholds.perFingerPinch[Trigger.indexPinch.rawValue])
        XCTAssertGreaterThan(indexBand.engage, 0.31, "must engage at measured made edge 0.31")
        XCTAssertLessThan(indexBand.release, 0.57, "must release and re-arm below measured rest edge 0.57")
        XCTAssertGreaterThanOrEqual(indexBand.release - indexBand.engage, Settings.minimumPinchGap)

        XCTAssertGreaterThan(settings.thresholds.crossRelease, 0.08)
        XCTAssertLessThan(settings.thresholds.crossEngage, 0.38)
        XCTAssertGreaterThan(settings.thresholds.twoHandPinchEngage, 0.35)
        XCTAssertLessThan(settings.thresholds.twoHandPinchRelease, 0.70)

        // Resetting thresholds restores every finger back to global defaults.
        settings.thresholds = TrackingThresholds()
        XCTAssertEqual(settings.thresholds.pinchEngage(for: .indexPinch, fallback: CGFloat(settings.pinchEngage)),
                       CGFloat(Settings().pinchEngage), accuracy: 1e-6)
    }

    func testGestureLogRoundTripsFrameAspectAndSetupFallbackOnReplay() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "HandTrackingAspectLog.\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = try GestureLog(directory: dir)

        let hand4x3 = PoseFixtures.openHand()
        var hand16x9 = hand4x3
        hand16x9.frameAspect = 16.0 / 9.0
        for (joint, pt) in hand4x3.joints {
            hand16x9.joints[joint] = CGPoint(x: 0.5 + (pt.x - 0.5) * 0.75, y: pt.y)
        }
        let livePinch = try XCTUnwrap(hand16x9.normalizedDistance(.thumbTip, .indexTip))
        log.write(time: Date(timeIntervalSince1970: 200), fps: 30, hands: [hand16x9], primary: hand16x9,
                  output: GestureRecognizer.Output(mode: .point, pointer: nil, actions: [], label: "Point"),
                  cursor: nil, sinceLastMs: 33, detectMs: 4, processMs: 6)
        log.finishAndWait()

        let frames = try GestureLogReplay.frames(in: log.url)
        XCTAssertEqual(frames.count, 1)
        let replayed = try XCTUnwrap(frames.first?.hands.first)
        XCTAssertEqual(replayed.frameAspect, 16.0 / 9.0, accuracy: 1e-4)
        XCTAssertEqual(try XCTUnwrap(replayed.normalizedDistance(.thumbTip, .indexTip)), livePinch, accuracy: 0.002)

        // Older log without per-frame aspect falls back to setup.camera dimensions, then 4:3 default.
        let legacyWithSetup = """
        {"time":1,"setup":{"camera":{"width":1280,"height":720}}}
        {"time":2,"label":"Point","hands":[{"chirality":"right","joints":{"wrist":[0.5,0.2],"indexMCP":[0.5,0.4]},"confidence":{"wrist":1,"indexMCP":1}}]}
        """
        let fromSetup = GestureLogReplay.frames(in: legacyWithSetup)
        XCTAssertEqual(fromSetup.first?.hands.first?.frameAspect ?? 0, 16.0 / 9.0, accuracy: 1e-4)

        let legacyNoSetup = """
        {"time":2,"label":"Point","hands":[{"chirality":"right","joints":{"wrist":[0.5,0.2],"indexMCP":[0.5,0.4]},"confidence":{"wrist":1,"indexMCP":1}}]}
        """
        let fromDefault = GestureLogReplay.frames(in: legacyNoSetup)
        XCTAssertEqual(fromDefault.first?.hands.first?.frameAspect ?? 0, 4.0 / 3.0, accuracy: 1e-4)
    }

    func testCameraResolutionPresetsAndDefaultsAreSafeOptIns() {
        XCTAssertEqual(CameraCapture.sessionPreset(for: .standard480p), .vga640x480)
        XCTAssertEqual(CameraCapture.sessionPreset(for: .hd720p), .hd1280x720)
        XCTAssertEqual(Settings().cameraResolution, .standard480p)
        XCTAssertFalse(Settings().preferHighFrameRate, "60 fps stays opt-in to avoid higher CPU load by default")
        XCTAssertFalse(Settings().dynamicROICrop, "ROI crop stays opt-in")
    }
}
