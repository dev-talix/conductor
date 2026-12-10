import CoreGraphics
import XCTest
@testable import Conductor

final class InputCoexistenceTests: XCTestCase {
    func testInputControllerTagsEventsSetsMouseDeltasAndClicksAtLiveLocation() throws {
        var live = CGPoint(x: 100, y: 120)
        var posted: [CGEvent] = []
        let controller = InputController(liveLocation: { live }, postEvent: { posted.append($0) })

        controller.move(to: CGPoint(x: 140, y: 170))
        let moveEvent = try XCTUnwrap(posted.last)
        XCTAssertEqual(moveEvent.getIntegerValueField(.eventSourceUserData), InputController.syntheticEventTag)
        XCTAssertEqual(moveEvent.getIntegerValueField(.mouseEventDeltaX), 40)
        XCTAssertEqual(moveEvent.getIntegerValueField(.mouseEventDeltaY), 50)
        XCTAssertTrue(PhysicalInputMonitor.isSynthetic(moveEvent))

        // A small 2px WindowServer readback lag right after a glide tick keeps the posted spot.
        live = CGPoint(x: 138, y: 170)
        controller.leftDown(clickCount: 1)
        XCTAssertEqual(posted.last?.location, CGPoint(x: 140, y: 170))
        controller.leftUp(clickCount: 1)

        // A real physical mouse move (>4px away) updates deltas and clicks at the live spot.
        live = CGPoint(x: 520, y: 310)
        controller.move(to: CGPoint(x: 521, y: 311))
        XCTAssertEqual(posted.last?.getIntegerValueField(.mouseEventDeltaX), 1)
        XCTAssertEqual(posted.last?.getIntegerValueField(.mouseEventDeltaY), 1)

        live = CGPoint(x: 610, y: 400)
        controller.rightClick()
        XCTAssertEqual(posted.last?.location, live)

        // releaseAll resyncs cached position with live hardware cursor.
        live = CGPoint(x: 750, y: 250)
        controller.releaseAll()
        XCTAssertEqual(controller.location, live)
    }

    func testPhysicalInputYieldStateHonorsKeyboardPolicyAndGracePeriod() {
        var state = PhysicalInputYieldState(enabled: true, yieldOnKeyboard: false, gracePeriod: 2.0)
        XCTAssertFalse(state.record(.keyboard, at: 10))
        XCTAssertFalse(state.isYielding(at: 10.5))

        XCTAssertTrue(state.record(.pointer, at: 10))
        XCTAssertTrue(state.isYielding(at: 11.9))
        XCTAssertFalse(state.isYielding(at: 12.0))

        state.yieldOnKeyboard = true
        XCTAssertTrue(state.record(.keyboard, at: 15))
        XCTAssertTrue(state.isYielding(at: 16.5))

        state.enabled = false
        XCTAssertFalse(state.isYielding(at: 16.5))
    }

    func testFramePipelineYieldWithReadyPoseDropsControlSoCursorNeverSnapsBack() {
        var settings = Settings()
        settings.requireReadyPose = true
        settings.yieldToPhysicalInput = true
        settings.physicalYieldSeconds = 2.0
        var pipeline = FramePipeline(settings)
        _ = pipeline.apply(settings, map: settings.gestureMap,
                           displays: [CGRect(x: 0, y: 0, width: 1000, height: 1000)], cameraMount: nil)
        _ = pipeline.setInputAllowed(true)

        // Take control with ready pose.
        for i in 0...20 {
            _ = pipeline.step(hands: [PoseFixtures.openHand(at: CGPoint(x: 0.3, y: 0.3))],
                              at: Double(i) * 0.03, cursorLocation: { CGPoint(x: 500, y: 500) })
        }
        let yieldCmds = pipeline.notePhysicalInput(.pointer, at: 1.0)
        XCTAssertTrue(yieldCmds.contains(.releaseAll))

        // After grace period expires, control was handed back so hand stays waiting without snapping cursor.
        let resumed = pipeline.step(hands: [PoseFixtures.openHand(at: CGPoint(x: 0.3, y: 0.3))],
                                    at: 3.5, cursorLocation: { CGPoint(x: 900, y: 900) })
        XCTAssertEqual(resumed.recognized.mode, .waiting)
        XCTAssertTrue(resumed.commands.isEmpty)
    }

    func testFramePipelineYieldWithoutReadyPoseAnchorsAtLiveCursorClearsPinchAndUpdatesFollowCursor() {
        var settings = Settings()
        settings.requireReadyPose = false
        settings.displayMode = .followCursor
        settings.yieldToPhysicalInput = true
        settings.physicalYieldSeconds = 2.0
        let left = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let right = CGRect(x: 1000, y: 0, width: 1000, height: 1000)
        var pipeline = FramePipeline(settings)
        _ = pipeline.apply(settings, map: settings.gestureMap, displays: [left, right], cameraMount: nil)
        _ = pipeline.setInputAllowed(true)

        // Start on left display and begin an unfinished pinch (1 frame, below pinchHold).
        _ = pipeline.step(hands: [PoseFixtures.openHand(at: CGPoint(x: 0.5, y: 0.5))], at: 0.0,
                          cursorLocation: { CGPoint(x: 200, y: 200) })
        _ = pipeline.step(hands: [PoseFixtures.pinched(at: CGPoint(x: 0.5, y: 0.5))], at: 0.03,
                          cursorLocation: { CGPoint(x: 200, y: 200) })
        XCTAssertEqual(pipeline.screen, left)

        // Physical mouse moves cursor onto right display.
        _ = pipeline.notePhysicalInput(.pointer, at: 0.04)
        let physicalCursor = CGPoint(x: 1800, y: 200)

        // First resumed frame: Follow Cursor picks right display, cursor anchors at physicalCursor
        // (no jump back to left), and the stale pre-yield pinch does not fire.
        let resumed = pipeline.step(hands: [PoseFixtures.pinched(at: CGPoint(x: 0.5, y: 0.5))], at: 2.5,
                                    cursorLocation: { physicalCursor })
        XCTAssertEqual(pipeline.screen, right, "Follow Cursor must re-target the display where the physical cursor rests")
        XCTAssertFalse(resumed.commands.contains { if case .leftDown = $0 { return true }; return false },
                       "stale pre-yield pinch timer must be cleared on yield")
        XCTAssertEqual(resumed.cursor, physicalCursor, "first resumed frame must anchor to the live cursor with zero jump")
    }

    func testInputSchedulerYieldImmediatelyStopsGlideAndDropsStaleFrames() {
        final class FakeSink: InputSink {
            var location = CGPoint.zero
            var commands: [InputCommand] = []
            func send(_ command: InputCommand) {
                commands.append(command)
                if case .move(let p) = command { location = p }
            }
        }
        var now: TimeInterval = 0
        let sink = FakeSink()
        let scheduler = InputScheduler(sink: sink, clock: { now }, cursor: { sink.location }, automaticTimers: false)
        var observed: [CGPoint] = []
        scheduler.setOnCursorMoved { observed.append($0) }
        _ = scheduler.start(onStall: { _ in })
        scheduler.submit([.move(CGPoint(x: 100, y: 0))], frameTime: 0.0)
        scheduler.flush()
        now = 1.0 / 60
        scheduler.tick()
        XCTAssertEqual(observed.count, 1)

        // Physical input arrives at t=0.02: glide stops and releases immediately.
        scheduler.yieldImmediately(at: 0.02, release: true)
        scheduler.flush()
        XCTAssertEqual(sink.commands.last, .releaseAll)
        // A late in-flight Vision frame from t=0.01 must be dropped.
        scheduler.submit([.move(CGPoint(x: 200, y: 0)), .leftDown(clickCount: 1)], frameTime: 0.01)
        scheduler.flush()
        now = 0.04
        scheduler.tick()
        XCTAssertEqual(observed.count, 1, "stopped glide and stale frames must not move the cursor after yield")
        scheduler.stop()
    }

    func testCursorRingConvertsTopLeftCGPointToBottomLeftAppKitOrigin() {
        let origin = CursorRing.appKitOrigin(forCGPoint: CGPoint(x: 200, y: 100), size: 56, primaryHeight: 1000)
        XCTAssertEqual(origin?.x ?? 0, 172, accuracy: 0.001)
        XCTAssertEqual(origin?.y ?? 0, 872, accuracy: 0.001)
        XCTAssertNil(CursorRing.appKitOrigin(forCGPoint: .zero, size: 56, primaryHeight: nil))
    }

    func testHandMapMatchesDisplaysByStableUUIDEvenWithDuplicateNames() {
        let first = (uuid: Optional("uuid-a"), visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 900),
                     frame: NSRect(x: 0, y: 0, width: 1000, height: 1000))
        let second = (uuid: Optional("uuid-b"), visibleFrame: NSRect(x: 1000, y: 0, width: 1000, height: 900),
                      frame: NSRect(x: 1000, y: 0, width: 1000, height: 1000))
        XCTAssertEqual(HandMap.preferredVisibleFrame(targetUUID: "uuid-b", screens: [first, second],
                                                     cursor: NSPoint(x: 100, y: 100)), second.visibleFrame)
        XCTAssertEqual(HandMap.preferredVisibleFrame(targetUUID: "uuid-a", screens: [first, second],
                                                     cursor: NSPoint(x: 1200, y: 100)), first.visibleFrame)
        XCTAssertEqual(HandMap.preferredVisibleFrame(targetUUID: nil, screens: [first, second],
                                                     cursor: NSPoint(x: 1200, y: 100)), second.visibleFrame)
    }
}
