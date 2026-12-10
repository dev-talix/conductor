import AppKit
import Foundation
import ServiceManagement

/// Manages the macOS Login Item registration through ServiceManagement.
enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled: return "Starts automatically when you log in."
        case .requiresApproval: return "Approve Conductor in System Settings > General > Login Items."
        case .notRegistered, .notFound: return "Off. Conductor starts only when you open it."
        @unknown default: return ""
        }
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Checks whether the app bundle is running from App Translocation or a temporary folder
/// like Downloads, where Sparkle updates and Accessibility grants do not persist cleanly.
enum AppLocation {
    static func warning(for bundleURL: URL = Bundle.main.bundleURL) -> String? {
        let path = bundleURL.path
        guard path.hasSuffix(".app") else { return nil }
        if path.contains("/AppTranslocation/") {
            return "Conductor is running from a translocated folder. Move Conductor.app to Applications so updates and Accessibility permission persist."
        }
        if path.hasPrefix("/Volumes/") || path.contains("/Downloads/") {
            return "Move Conductor.app to Applications so automatic updates and Accessibility permission persist across launches."
        }
        return nil
    }
}

/// Detects whether another instance of this bundle is already running.
enum SingleInstance {
    static func runningOtherInstance(bundleID: String? = Bundle.main.bundleIdentifier,
                                     currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
                                     environment: [String: String] = ProcessInfo.processInfo.environment) -> NSRunningApplication? {
        guard environment["XCTestConfigurationFilePath"] == nil,
              environment["CONDUCTOR_ALLOW_MULTIPLE"] != "1",
              let bundleID, !bundleID.isEmpty else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != currentPID && !$0.isTerminated }
    }

    static func anotherInstanceIsRunning(bundleID: String? = Bundle.main.bundleIdentifier,
                                         currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
                                         environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        runningOtherInstance(bundleID: bundleID, currentPID: currentPID, environment: environment) != nil
    }
}

/// Tracks suspend/resume across Mac sleep, display sleep, screen lock, and fast user switching so
/// tracking never stays active on the lock screen and only resumes if it was running (or already
/// pending a resume) before the system suspended it.
struct SystemSuspendState: Equatable {
    private(set) var activeReasons: Set<String> = []
    private(set) var shouldResume = false

    var isSuspended: Bool { !activeReasons.isEmpty }

    /// Records a system suspend event. Preserves `shouldResume` if tracking was running, if a start
    /// was in flight, or if a previous wake resume had not yet finished starting capture.
    /// Returns true when active tracking should stop now.
    mutating func suspend(reason: String, wasRunning: Bool, startInFlight: Bool = false) -> Bool {
        let wasSuspended = isSuspended
        activeReasons.insert(reason)
        if wasRunning || startInFlight {
            shouldResume = true
        }
        return !wasSuspended && wasRunning
    }

    /// Marks that a start completed camera permission while already suspended so it resumes later.
    mutating func deferStartUntilResume() {
        if isSuspended { shouldResume = true }
    }

    /// Records a system wake/unlock event. Returns true when tracking should attempt to resume now.
    /// `shouldResume` remains true until `markResumed()` or `userChangedTracking()` is called, so a
    /// second suspend during a wake delay never loses the pending resume.
    mutating func resume(reason: String) -> Bool {
        guard activeReasons.remove(reason) != nil else { return false }
        return !isSuspended && shouldResume
    }

    /// Clears `shouldResume` once capture has actually restarted after wake.
    mutating func markResumed() {
        shouldResume = false
    }

    /// The user manually started or stopped tracking; drop any pending auto-resume.
    mutating func userChangedTracking() {
        shouldResume = false
    }
}
