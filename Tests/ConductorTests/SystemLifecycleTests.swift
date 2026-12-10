import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import Conductor

final class SystemLifecycleTests: XCTestCase {
    func testSuspendAndResumeOnlyRestartsIfTrackingWasRunning() {
        var state = SystemSuspendState()
        XCTAssertFalse(state.suspend(reason: "sleep", wasRunning: false))
        XCTAssertTrue(state.isSuspended)
        XCTAssertFalse(state.resume(reason: "sleep"))
        XCTAssertFalse(state.isSuspended)

        XCTAssertTrue(state.suspend(reason: "sleep", wasRunning: true))
        XCTAssertTrue(state.resume(reason: "sleep"))
        XCTAssertFalse(state.resume(reason: "sleep"), "second wake does not re-trigger")
    }

    func testOverlappingSuspendReasonsWaitUntilAllClear() {
        var state = SystemSuspendState()
        XCTAssertTrue(state.suspend(reason: "displaySleep", wasRunning: true))
        XCTAssertFalse(state.suspend(reason: "sessionLock", wasRunning: false))
        XCTAssertFalse(state.resume(reason: "displaySleep"), "still locked")
        XCTAssertTrue(state.resume(reason: "sessionLock"), "all reasons cleared")
    }

    func testManualUserActionClearsPendingResume() {
        var state = SystemSuspendState()
        XCTAssertTrue(state.suspend(reason: "sleep", wasRunning: true))
        state.userChangedTracking()
        XCTAssertFalse(state.resume(reason: "sleep"))
    }

    func testSecondSuspendDuringWakeDelayPreservesPendingResume() {
        var state = SystemSuspendState()
        XCTAssertTrue(state.suspend(reason: "sleep", wasRunning: true))
        XCTAssertTrue(state.resume(reason: "sleep"))
        // Wake delay is still running (state.isRunning == false) when screen locks.
        XCTAssertFalse(state.suspend(reason: "screenLock", wasRunning: false))
        XCTAssertTrue(state.resume(reason: "screenLock"), "pending resume must survive a lock during wake delay")
        state.markResumed()
        XCTAssertFalse(state.resume(reason: "screenLock"))
    }

    func testSuspendWhileStartInFlightDefersStartUntilResume() {
        var state = SystemSuspendState()
        XCTAssertFalse(state.suspend(reason: "screenLock", wasRunning: false, startInFlight: true))
        state.deferStartUntilResume()
        XCTAssertTrue(state.resume(reason: "screenLock"))
    }

    func testCameraRecoveryNeverRestartsWhenPausedOrSuspended() {
        XCTAssertFalse(CameraCapture.shouldRestartSession(wantsRunning: false, isRunning: false, hasInput: true))
        XCTAssertFalse(CameraCapture.shouldRestartSession(wantsRunning: true, isRunning: true, hasInput: true))
        XCTAssertFalse(CameraCapture.shouldRestartSession(wantsRunning: true, isRunning: false, hasInput: false))
        XCTAssertTrue(CameraCapture.shouldRestartSession(wantsRunning: true, isRunning: false, hasInput: true))
    }

    func testGlobalHotKeyValidationRejectsBareTypingKeysAndAcceptsModifiersOrFunctionKeys() {
        let plainA = Shortcut(keyCode: UInt16(kVK_ANSI_A), modifiers: 0)
        XCTAssertFalse(HotKey.isValidGlobalShortcut(plainA))
        let shiftA = Shortcut(keyCode: UInt16(kVK_ANSI_A), modifiers: CGEventFlags.maskShift.rawValue)
        XCTAssertFalse(HotKey.isValidGlobalShortcut(shiftA))
        let cmdA = Shortcut(keyCode: UInt16(kVK_ANSI_A), modifiers: CGEventFlags.maskCommand.rawValue)
        XCTAssertTrue(HotKey.isValidGlobalShortcut(cmdA))
        let f6 = Shortcut(keyCode: UInt16(kVK_F6), modifiers: 0)
        XCTAssertTrue(HotKey.isValidGlobalShortcut(f6))
        XCTAssertTrue(HotKey.isValidGlobalShortcut(HotKey.defaultShortcut))
    }

    func testAppLocationWarnsForTranslocationDownloadsAndVolumes() {
        XCTAssertNil(AppLocation.warning(for: URL(fileURLWithPath: "/Applications/Conductor.app")))
        XCTAssertNil(AppLocation.warning(for: URL(fileURLWithPath: "/usr/local/bin/Conductor")))
        XCTAssertNotNil(AppLocation.warning(for: URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/1234/d/Conductor.app")))
        XCTAssertNotNil(AppLocation.warning(for: URL(fileURLWithPath: "/Users/test/Downloads/Conductor.app")))
        XCTAssertNotNil(AppLocation.warning(for: URL(fileURLWithPath: "/Volumes/Conductor/Conductor.app")))
    }

    func testSingleInstanceSkipsInsideTestHarness() {
        XCTAssertFalse(SingleInstance.anotherInstanceIsRunning(
            bundleID: "com.talix.conductor",
            environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))
    }

    func testHotKeyCarbonModifiersMatchCGEventFlags() {
        let all: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let carbon = HotKey.carbonModifiers(from: all)
        XCTAssertEqual(carbon, UInt32(cmdKey | optionKey | controlKey | shiftKey))
        XCTAssertEqual(HotKey.carbonModifiers(from: []), 0)
    }

    func testFilenameTimestampUsesStrictPOSIXDigits() {
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        let stamp = GestureLog.filenameTimestamp(for: date)
        XCTAssertNotNil(stamp.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}$"#, options: .regularExpression),
                        "Timestamp \(stamp) must match ingest's strict ASCII filename regex")
    }
}
