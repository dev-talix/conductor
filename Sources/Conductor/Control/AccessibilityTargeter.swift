import ApplicationServices
import CoreGraphics
import Foundation
import os
import QuartzCore

/// Queries the macOS Accessibility element under the cursor on a dedicated background utility queue
/// with a strict IPC timeout so sluggish or Electron apps can never block camera frames, input
/// posting, or the main thread.
final class AccessibilityTargeter: @unchecked Sendable {
    /// Hard IPC timeout (seconds) on every AXUIElement query.
    static let messagingTimeout: Float = 0.04
    /// Maximum query rate (Hz) to keep cross-process AX IPC lightweight.
    static let minQueryInterval: TimeInterval = 1.0 / 15.0
    /// Re-query after moving at least this far, or when the cached snapshot ages past `refreshAge`.
    static let minMoveDistance: CGFloat = 3
    static let refreshAge: TimeInterval = 0.22

    private struct State {
        var latest: TargetMagnet.TargetSnapshot?
        var inFlight = false
        var generation: UInt64 = 0
        var lastQueryTime: TimeInterval = 0
        var lastQueryPoint: CGPoint?
    }

    private let queue = DispatchQueue(label: "com.talix.conductor.axtarget", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let systemWide: AXUIElement

    init() {
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, Self.messagingTimeout)
        systemWide = root
    }

    /// Non-blocking snapshot read for the camera/pipeline queue.
    func snapshot() -> TargetMagnet.TargetSnapshot? {
        state.withLock { $0.latest }
    }

    func reset() {
        state.withLock {
            $0.generation &+= 1
            $0.latest = nil
            $0.lastQueryPoint = nil
            $0.lastQueryTime = 0
        }
    }

    /// Requests an asynchronous AX lookup around `point` (global CGEvent top-left coordinates).
    /// Drops requests while one IPC call is already in flight so slow apps never build a backlog,
    /// and tags each lookup with a generation so a completed probe can never undo `reset()`.
    func requestProbe(at point: CGPoint, time: TimeInterval = CACurrentMediaTime(),
                      enabled: Bool, trusted: Bool) {
        guard enabled, trusted else {
            state.withLock {
                $0.generation &+= 1
                $0.latest = nil
            }
            return
        }
        let dispatchGeneration: UInt64? = state.withLock { s in
            guard !s.inFlight else { return nil }
            guard time - s.lastQueryTime >= Self.minQueryInterval else { return nil }
            if let prev = s.lastQueryPoint,
               point.distance(to: prev) < Self.minMoveDistance,
               time - s.lastQueryTime < Self.refreshAge {
                return nil
            }
            s.inFlight = true
            s.lastQueryTime = time
            s.lastQueryPoint = point
            return s.generation
        }
        guard let generation = dispatchGeneration else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let result = self.probeOwned(at: point)
            self.state.withLock { s in
                if s.generation == generation {
                    s.latest = result
                }
                s.inFlight = false
            }
        }
    }

    private func probeOwned(at point: CGPoint) -> TargetMagnet.TargetSnapshot? {
        var rawElement: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &rawElement)
        guard err == .success, let element = rawElement else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)

        // Walk up at most 2 parents when hovering over text/icons nested inside a clickable button/link.
        var candidate: AXUIElement = element
        for _ in 0...2 {
            if let role = Self.role(of: candidate) {
                let isClickable = TargetMagnet.clickableRoles.contains(role)
                let isText = TargetMagnet.textInputRoles.contains(role)
                if isClickable || isText {
                    guard let frame = Self.frame(of: candidate) else { return nil }
                    return TargetMagnet.TargetSnapshot(
                        frame: frame, role: role, isTextInput: isText, updatedAt: CACurrentMediaTime()
                    )
                }
            }
            guard let parent = Self.parent(of: candidate) else { break }
            AXUIElementSetMessagingTimeout(parent, Self.messagingTimeout)
            candidate = parent
        }
        return nil
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
