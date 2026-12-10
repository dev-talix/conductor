import CoreGraphics
import XCTest
@testable import Conductor

final class AssistiveCoreTests: XCTestCase {
    // MARK: - TargetMagnet

    func testTargetMagnetPullsSlowPointerTowardCompactButtonAndIgnoresFastMoves() {
        var magnet = TargetMagnet()
        let button = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 100, y: 100, width: 40, height: 24),
            role: "AXButton", isTextInput: false, updatedAt: 1.0
        )

        // Seed slow motion (10 px / 0.1 s = 100 pt/s < fullAssistSpeed).
        _ = magnet.apply(to: CGPoint(x: 102, y: 102), at: 1.0, target: button,
                         enabled: true, strength: 0.5, suppressed: false)
        let slow = magnet.apply(to: CGPoint(x: 105, y: 104), at: 1.1, target: button,
                                enabled: true, strength: 0.5, suppressed: false)
        XCTAssertGreaterThan(slow.point.x, 105, "should pull toward center x=120")
        XCTAssertLessThan(slow.point.x, 120, "pull stays bounded so cursor escapes cleanly")
        XCTAssertEqual(slow.snappedFrame, button.frame)

        // Fast ballistic move (60 px / 0.05 s = 1200 pt/s > cutoffSpeed) disables pull completely.
        let fast = magnet.apply(to: CGPoint(x: 118, y: 112), at: 1.11, target: button,
                                enabled: true, strength: 0.5, suppressed: false)
        XCTAssertEqual(fast.point, CGPoint(x: 118, y: 112))
        XCTAssertNil(fast.snappedFrame)
    }

    func testTargetMagnetSuppressesDuringDragDeadZoneTextFieldsHugeContainersAndStaleSnapshots() {
        var magnet = TargetMagnet()
        let small = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 100, y: 100, width: 32, height: 32),
            role: "AXButton", isTextInput: false, updatedAt: 1.0
        )
        let pt = CGPoint(x: 104, y: 104)

        // Suppressed (drag / pinchDeadZone / scroll): zero pull.
        let suppressed = magnet.apply(to: pt, at: 1.05, target: small, enabled: true, strength: 0.8, suppressed: true)
        XCTAssertEqual(suppressed.point, pt)
        XCTAssertNil(suppressed.snappedFrame)

        // Stale snapshot (> 0.35 s old): zero pull.
        let stale = magnet.apply(to: pt, at: 1.5, target: small, enabled: true, strength: 0.8, suppressed: false)
        XCTAssertEqual(stale.point, pt)

        // Text field: reports overTextInput without pulling cursor away from caret placement.
        let field = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 100, y: 100, width: 200, height: 30),
            role: "AXTextField", isTextInput: true, updatedAt: 1.5
        )
        let textRes = magnet.apply(to: pt, at: 1.55, target: field, enabled: true, strength: 0.8, suppressed: false)
        XCTAssertEqual(textRes.point, pt)
        XCTAssertNil(textRes.snappedFrame)
        XCTAssertTrue(textRes.overTextInput)

        // Huge container (> maxTargetWidth): zero pull.
        let banner = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 0, y: 0, width: 600, height: 200),
            role: "AXButton", isTextInput: false, updatedAt: 1.55
        )
        let hugeRes = magnet.apply(to: pt, at: 1.6, target: banner, enabled: true, strength: 0.8, suppressed: false)
        XCTAssertEqual(hugeRes.point, pt)
    }

    func testTargetMagnetExposesUnassistedCursorForAXProbeAndKeepsPullOnOneShotClickFrame() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.pointerMode = .relative
        settings.targetMagnetism = true
        settings.magnetStrength = 0.6
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(true)

        // Button ends at x=140; raw cursor starts at x=142 (inside the 16 px halo, adjacent text field).
        let button = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 100, y: 400, width: 40, height: 24),
            role: "AXButton", isTextInput: false, updatedAt: 1.0
        )
        let hand = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        let aimed = pipeline.step(hands: [hand], accessibleTarget: button, at: 1.0) { CGPoint(x: 142, y: 412) }
        XCTAssertLessThan(aimed.cursor!.x, 140, "assisted cursor pulled toward button center")
        XCTAssertEqual(aimed.unassistedCursor!.x, 142, accuracy: 0.01,
                       "unassisted cursor stays at x=142 so the next AX probe sees an adjacent text field")

        // Arm one-shot right-click and fire by pinch: click frame must NOT snap back to raw x=142 before clicking.
        pipeline.armClickAction(.rightClick)
        let clickOut = pipeline.step(hands: [PoseFixtures.pinched(.indexTip, at: CGPoint(x: 0.5, y: 0.5))],
                                     accessibleTarget: button, at: 1.08) { aimed.cursor }
        XCTAssertEqual(clickOut.cursor!.x, aimed.cursor!.x, accuracy: 0.01,
                       "one-shot click frame must preserve the assisted aim point")
        XCTAssertFalse(clickOut.commands.contains { if case .move = $0 { return true }; return false })
    }

    func testTargetMagnetInRelativePipelineDoesNotAccumulateDrift() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.pointerMode = .relative
        settings.targetMagnetism = true
        settings.magnetStrength = 0.6
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(true)

        let button = TargetMagnet.TargetSnapshot(
            frame: CGRect(x: 500, y: 400, width: 40, height: 24),
            role: "AXButton", isTextInput: false, updatedAt: 1.0
        )
        let hand = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        var cursors: [CGPoint] = []
        for i in 0..<20 {
            let t = 1.0 + Double(i) * 0.03
            var snap = button
            snap.updatedAt = t
            let out = pipeline.step(hands: [hand], accessibleTarget: snap, at: t) { CGPoint(x: 504, y: 412) }
            if let c = out.cursor { cursors.append(c) }
        }
        XCTAssertEqual(cursors.count, 20)
        XCTAssertEqual(cursors.first!.x, cursors.last!.x, accuracy: 0.01)
        XCTAssertGreaterThan(cursors.last!.x, 504)
        XCTAssertLessThan(cursors.last!.x, 520)
    }

    // MARK: - Sticky Drag (dragLock)

    func testStickyDragLocksMovesFreelyAndDropsOnPinchDoubleClickProfileSwapOrYield() {
        var config = GestureRecognizer.Config.instant
        config.requireReadyPose = false
        var map = GestureMap.standard
        map[.middlePinch] = .dragLock
        map[.ringPinch] = .doubleClick
        var recognizer = GestureRecognizer(config: config, map: map)

        let open = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        _ = recognizer.update(hands: [open], at: 0.0)

        // Middle pinch locks sticky drag.
        let lockOut = recognizer.update(hands: [PoseFixtures.pinched(.middleTip, at: CGPoint(x: 0.5, y: 0.5))], at: 0.1)
        XCTAssertEqual(lockOut.actions, [.leftDown(clickCount: 1)])
        XCTAssertEqual(lockOut.events, [.dragLockedOn])
        XCTAssertTrue(recognizer.dragLocked)

        // Open hand moves freely while staying in drag mode with dragLocked feedback.
        let moveOut = recognizer.update(hands: [PoseFixtures.openHand(at: CGPoint(x: 0.7, y: 0.6))], at: 0.2)
        XCTAssertEqual(moveOut.mode, .drag)
        XCTAssertTrue(moveOut.feedback.dragLocked)
        XCTAssertFalse(moveOut.pointerFrozen)
        XCTAssertNotNil(moveOut.pointer)
        XCTAssertTrue(moveOut.actions.isEmpty)

        // Firing a bound Double Click while dragLocked must drop dragLocked cleanly so state stays in sync.
        let dblOut = recognizer.update(hands: [PoseFixtures.pinched(.ringTip, at: CGPoint(x: 0.7, y: 0.6))], at: 0.25)
        XCTAssertFalse(recognizer.dragLocked)
        XCTAssertTrue(dblOut.events.contains(.dragLockedOff))
        XCTAssertEqual(dblOut.actions.first, .leftUp(clickCount: 1))
        _ = recognizer.update(hands: [open], at: 0.3)

        // Lock again -> index pinch tap drops sticky drag once and releasing that pinch emits no extra leftUp.
        _ = recognizer.update(hands: [PoseFixtures.pinched(.middleTip, at: CGPoint(x: 0.5, y: 0.5))], at: 0.35)
        XCTAssertTrue(recognizer.dragLocked)
        _ = recognizer.update(hands: [open], at: 0.4)
        let dropOut = recognizer.update(hands: [PoseFixtures.pinched(.indexTip, at: CGPoint(x: 0.7, y: 0.6))], at: 0.45)
        XCTAssertEqual(dropOut.actions, [.leftUp(clickCount: 1)])
        XCTAssertEqual(dropOut.events, [.dragLockedOff])
        XCTAssertFalse(recognizer.dragLocked)
        let releaseAfterDrop = recognizer.update(hands: [PoseFixtures.openHand(at: CGPoint(x: 0.7, y: 0.6))], at: 0.5)
        XCTAssertTrue(releaseAfterDrop.actions.isEmpty)

        // Lock again -> profile map swap MUST release sticky drag cleanly.
        _ = recognizer.update(hands: [PoseFixtures.pinched(.middleTip, at: CGPoint(x: 0.5, y: 0.5))], at: 0.55)
        XCTAssertTrue(recognizer.dragLocked)
        let swapped = recognizer.replaceMap(.standard)
        XCTAssertEqual(swapped, [.leftUp(clickCount: 1)])
        XCTAssertFalse(recognizer.dragLocked)

        // Restore dragLock binding, lock again, verify yieldToPhysicalInput releases held button.
        _ = recognizer.replaceMap(map)
        _ = recognizer.update(hands: [open], at: 0.6)
        _ = recognizer.update(hands: [PoseFixtures.pinched(.middleTip, at: CGPoint(x: 0.5, y: 0.5))], at: 0.65)
        XCTAssertTrue(recognizer.dragLocked)
        let yielded = recognizer.yieldToPhysicalInput()
        XCTAssertEqual(yielded, [.leftUp(clickCount: 1)])
        XCTAssertFalse(recognizer.dragLocked)
    }

    // MARK: - Multi-Action Dwell, Action Bar One-Shot Separation & Scroll Mode Dwell Exit

    func testMultiActionDwellStaleRefreshGuardAndExternalScrollModeRestExit() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.dwellClick = true
        settings.dwellTime = 0.5
        settings.dwellAction = .rightClick
        settings.dwellResetToLeftClick = true
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(true)

        let hand = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        _ = pipeline.step(hands: [hand], at: 0.0) { .zero }
        let rightOut = pipeline.step(hands: [hand], at: 0.6) { .zero }
        XCTAssertTrue(rightOut.commands.contains(.rightClick))
        XCTAssertTrue(rightOut.recognized.events.contains(.dwellActionReset(consumed: .rightClick)))

        // Stale refresh with the old `.rightClick` must NOT re-arm right-click.
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        let moved = PoseFixtures.openHand(at: CGPoint(x: 0.65, y: 0.5))
        _ = pipeline.step(hands: [moved], at: 0.7) { .zero }
        _ = pipeline.step(hands: [moved], at: 0.8) { .zero }
        let nextOut = pipeline.step(hands: [moved], at: 1.4) { .zero }
        XCTAssertTrue(nextOut.commands.contains(.leftDown(clickCount: 1)))
        XCTAssertFalse(nextOut.commands.contains(.rightClick))

        // Dwell-entered scroll mode stays active without a bound scrollMode gesture, AND exits
        // cleanly back to pointer mode when the user rests motionless in the dead zone for 2 s.
        pipeline.armClickAction(.scrollMode)
        let third = PoseFixtures.openHand(at: CGPoint(x: 0.4, y: 0.5))
        _ = pipeline.step(hands: [third], at: 1.5) { .zero }
        _ = pipeline.step(hands: [third], at: 1.6) { .zero }
        let scrollEnter = pipeline.step(hands: [third], at: 2.2) { .zero }
        XCTAssertEqual(scrollEnter.recognized.mode, .scrollMode)
        // Neutral settles over 0.3 s (2.2 -> 2.6), starts rest timer at 2.95, exits after 2.0 s at 5.0.
        let scrollSettling = pipeline.step(hands: [third], at: 2.6) { .zero }
        XCTAssertEqual(scrollSettling.recognized.mode, .scrollMode)
        let scrollRestStart = pipeline.step(hands: [third], at: 2.95) { .zero }
        XCTAssertEqual(scrollRestStart.recognized.mode, .scrollMode)
        let scrollExit = pipeline.step(hands: [third], at: 5.0) { .zero }
        XCTAssertEqual(scrollExit.recognized.mode, .point,
                       "dwell-entered scroll mode must provide a hands-free rest-to-exit back to pointer")
    }

    func testTransientActionBarOneShotClearsEvenWhenAutoResetIsOff() {
        var config = GestureRecognizer.Config.instant
        config.requireReadyPose = false
        config.dwellClick = true
        config.dwellTime = 0.4
        config.dwellAction = .leftClick
        config.dwellResetToLeftClick = false
        var recognizer = GestureRecognizer(config: config, map: .standard)

        let open = PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))
        _ = recognizer.update(hands: [open], at: 0.0)
        recognizer.armClickAction(.rightClick)

        // Consuming by pinch fires rightClick once without touching persisted dwellAction.
        let pinched = recognizer.update(hands: [PoseFixtures.pinched(.indexTip, at: CGPoint(x: 0.5, y: 0.5))], at: 0.1)
        XCTAssertEqual(pinched.actions, [.rightClick])
        XCTAssertNil(recognizer.armedClickAction)
        XCTAssertEqual(recognizer.config.dwellAction, .leftClick)

        // Release pinch at open, then move away to rearm dwell and hold still -> fires normal left click.
        _ = recognizer.update(hands: [open], at: 0.2)
        let moved = PoseFixtures.openHand(at: CGPoint(x: 0.65, y: 0.5))
        _ = recognizer.update(hands: [moved], at: 0.3)
        let dwell = recognizer.update(hands: [moved], at: 0.8)
        XCTAssertEqual(dwell.actions, [.leftDown(clickCount: 1), .leftUp(clickCount: 1)])
    }

    // MARK: - Hands-Free Hot-Corner Pause / Resume

    func testHotCornerRequiresOvershootPastBoxEdgeAndSurvivesDroppedFrameWithoutOscillating() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.dwellClick = true
        settings.dwellTime = 0.6
        settings.hotCornerPause = .topRight
        settings.mirrored = false
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(true)

        // Inside the screen's own top-right corner (box.maxX - 0.01, box.minY + 0.01 in view space)
        // must NOT engage hot corner so Control Center / menu bar items remain usable!
        let box = pipeline.box
        let insideScreenCorner = PoseFixtures.openHand(at: CGPoint(x: box.maxX - 0.01, y: 1 - (box.minY + 0.01)))
        let insideStart = pipeline.step(hands: [insideScreenCorner], at: 0.0) { .zero }
        XCTAssertEqual(insideStart.recognized.feedback.hotCorner, 0)

        // Pushing slightly past the box corner into the camera frame border engages hot corner cleanly.
        let pastCorner = PoseFixtures.openHand(at: CGPoint(x: min(0.99, box.maxX + 0.05), y: min(0.99, 1 - max(0.01, box.minY - 0.05))))
        let centerHand = PoseFixtures.openHand(at: CGPoint(x: 0.50, y: 0.50))

        _ = pipeline.step(hands: [pastCorner], at: 0.1) { .zero }
        let mid = pipeline.step(hands: [pastCorner], at: 0.75) { .zero }
        XCTAssertFalse(mid.commands.contains(where: \.isClick), "dwell click suppressed while pausing in hot corner")
        XCTAssertGreaterThan(mid.recognized.feedback.hotCorner, 0.7)

        // At 0.95s: pauses tracking and cancels glide.
        let paused = pipeline.step(hands: [pastCorner], at: 0.95) { .zero }
        XCTAssertEqual(paused.recognized.mode, .paused)
        XCTAssertTrue(paused.recognized.events.contains(.paused))
        XCTAssertTrue(paused.commands.contains(.cancelGlide))

        // Drop a single hand frame while parked in the corner: latch MUST persist (must NOT re-trigger resume).
        _ = pipeline.step(hands: [], at: 1.0) { .zero }
        _ = pipeline.step(hands: [pastCorner], at: 1.05) { .zero }
        let stillPaused = pipeline.step(hands: [pastCorner], at: 2.0) { .zero }
        XCTAssertEqual(stillPaused.recognized.mode, .paused,
                       "missed frame while parked in corner must not clear rearm latch")

        // Leave corner to rearm, then push back past corner for 0.8s -> resumes cleanly.
        _ = pipeline.step(hands: [centerHand], at: 2.1) { .zero }
        _ = pipeline.step(hands: [pastCorner], at: 2.2) { .zero }
        let resumed = pipeline.step(hands: [pastCorner], at: 3.05) { .zero }
        XCTAssertEqual(resumed.recognized.mode, .point)
        XCTAssertTrue(resumed.recognized.events.contains(.resumed))
    }

    // MARK: - Relative-Mode Clutch

    func testRelativeModeClutchRequiresDistinctChiralityHoldAndCancelsGlide() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.pointerMode = .relative
        settings.relativeClutch = true
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: .standard, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(true)

        let right1 = PoseFixtures.openHand(at: CGPoint(x: 0.4, y: 0.5))
        var leftOpen = PoseFixtures.openHand(at: CGPoint(x: 0.7, y: 0.5))
        leftOpen.chirality = .left

        _ = pipeline.step(hands: [right1], at: 0.0) { CGPoint(x: 500, y: 400) }

        // Unknown-chirality second hand must NOT engage clutch.
        var unknownOther = PoseFixtures.openHand(at: CGPoint(x: 0.7, y: 0.5))
        unknownOther.chirality = .unknown
        let noClutch = pipeline.step(hands: [right1, unknownOther], at: 0.25) { CGPoint(x: 500, y: 400) }
        XCTAssertFalse(noClutch.recognized.feedback.clutched)

        // Distinct left open hand held >= 150 ms engages clutch and emits cancelGlide.
        _ = pipeline.step(hands: [right1, leftOpen], at: 0.30) { CGPoint(x: 500, y: 400) }
        let right2 = PoseFixtures.openHand(at: CGPoint(x: 0.6, y: 0.5))
        let clutched = pipeline.step(hands: [right2, leftOpen], at: 0.48) { CGPoint(x: 500, y: 400) }
        XCTAssertTrue(clutched.recognized.feedback.clutched)
        XCTAssertNil(clutched.cursor)
        XCTAssertTrue(clutched.commands.contains(.cancelGlide))

        // Lower left hand -> relative pointer re-anchors at parked cursor (500, 400) with no jump.
        let resumed = pipeline.step(hands: [right2], at: 0.55) { CGPoint(x: 500, y: 400) }
        XCTAssertFalse(resumed.recognized.feedback.clutched)
        XCTAssertEqual(resumed.cursor, CGPoint(x: 500, y: 400))
    }

    // MARK: - System Action Gating, Assistive Actions & Backwards-Compatible Settings

    func testSystemActionsBlockedWhenInputNotAllowed() {
        var settings = Settings()
        settings.requireReadyPose = false
        var map = GestureMap.standard
        map[.indexPinch] = .missionControl
        var pipeline = FramePipeline(settings)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        _ = pipeline.apply(settings, map: map, displays: [display], cameraMount: (500, display))
        _ = pipeline.setInputAllowed(false)

        let open = PoseFixtures.openHand()
        _ = pipeline.step(hands: [open], at: 0.0) { .zero }
        let denied = pipeline.step(hands: [PoseFixtures.pinched(.indexTip)], at: 0.1) { .zero }
        XCTAssertFalse(denied.recognized.events.contains { if case .systemAction = $0 { return true }; return false },
                       "system actions must be stripped when Accessibility input is not allowed")
    }

    func testNewAssistiveActionsFireExpectedCommandsEventsAndCodableRoundTrip() throws {
        var config = GestureRecognizer.Config.instant
        config.requireReadyPose = false
        var map = GestureMap.standard
        map[.indexPinch] = .undo
        map[.middlePinch] = .dictation
        map[.ringPinch] = .actionMenu
        map[.littlePinch] = .accessibilityKeyboard
        map[.crossedFingers] = .missionControl

        let encoded = try JSONEncoder().encode(map)
        let decoded = try JSONDecoder().decode(GestureMap.self, from: encoded)
        XCTAssertEqual(decoded, map)

        var recognizer = GestureRecognizer(config: config, map: map)
        let open = PoseFixtures.openHand()
        _ = recognizer.update(hands: [open], at: 0.0)

        let undoOut = recognizer.update(hands: [PoseFixtures.pinched(.indexTip)], at: 0.1)
        XCTAssertEqual(undoOut.actions, [.shortcut(Shortcut(keyCode: 6, modifiers: CGEventFlags.maskCommand.rawValue))])
        _ = recognizer.update(hands: [open], at: 0.2)

        let dictOut = recognizer.update(hands: [PoseFixtures.pinched(.middleTip)], at: 0.3)
        XCTAssertEqual(dictOut.events, [.systemAction(.dictation)])
        _ = recognizer.update(hands: [open], at: 0.4)

        let menuOut = recognizer.update(hands: [PoseFixtures.pinched(.ringTip)], at: 0.5)
        XCTAssertEqual(menuOut.events, [.toggleActionMenu])
        _ = recognizer.update(hands: [open], at: 0.6)

        let kbOut = recognizer.update(hands: [PoseFixtures.pinched(.littleTip)], at: 0.7)
        XCTAssertEqual(kbOut.events, [.systemAction(.accessibilityKeyboard)])
    }

    func testSymbolicHotKeyParserAndMicroReachSettingsNormalizeCleanly() throws {
        let valid: [String: Any] = [
            "enabled": true,
            "value": ["parameters": [100, 96, Int(NSEvent.ModifierFlags.command.rawValue)]]
        ]
        let parsed = try XCTUnwrap(AssistiveSystemActions.parseSymbolicHotKey(valid))
        XCTAssertEqual(parsed.keyCode, 96)
        XCTAssertTrue(parsed.flags.contains(.maskCommand))

        let fnDoubleTap: [String: Any] = [
            "enabled": true,
            "value": ["parameters": [65535, 65535, 0]]
        ]
        XCTAssertNil(AssistiveSystemActions.parseSymbolicHotKey(fnDoubleTap))

        var s = Settings()
        s.boxWidth = 0.15
        s.boxHeight = 0.15
        s.magnetStrength = 1.5
        let normalized = s.normalized()
        XCTAssertEqual(normalized.boxWidth, 0.15, accuracy: 1e-6)
        XCTAssertEqual(normalized.magnetStrength, 1.0, accuracy: 1e-6)

        let legacy = try XCTUnwrap(Settings(stored: Data("{\"boxWidth\":0.5}".utf8)))
        XCTAssertEqual(legacy.boxWidth, 0.5, accuracy: 1e-6)
        XCTAssertEqual(legacy.dwellAction, .leftClick)
        XCTAssertTrue(legacy.targetMagnetism)
        XCTAssertFalse(legacy.showActionBar)
        XCTAssertFalse(legacy.relativeClutch)
        XCTAssertEqual(legacy.hotCornerPause, .none)
    }
}
