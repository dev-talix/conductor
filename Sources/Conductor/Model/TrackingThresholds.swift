import CoreGraphics
import Foundation

/// Centralized, user-calibratable gesture and hand thresholds. Every default matches the
/// empirically tuned baseline so upgrading existing installs changes no behavior until personalized.
struct TrackingThresholds: Codable, Equatable, Sendable {
    /// Per-finger pinch override in hand scales. Release is kept at least `Settings.minimumPinchGap`
    /// above engage by `normalized()`.
    struct FingerPinch: Codable, Equatable, Sendable {
        var engage: Double
        var release: Double

        func normalized() -> FingerPinch {
            let clampedEngage = max(0.1, min(0.7, engage))
            let clampedRelease = max(clampedEngage + Settings.minimumPinchGap, min(1.0, release))
            return FingerPinch(engage: clampedEngage, release: clampedRelease)
        }
    }

    /// Thumb tip to index knuckle (hand scales) for the flat open hand (ready pose).
    var openHandThumbOut = Double(HandPose.openHandThumbOut)
    /// Thumb tip to index knuckle (hand scales) for the pointing sign.
    var pointingThumbOut = Double(HandPose.pointingThumbOut)
    /// Palm width over hand scale at or above which palm faces camera enough for finger crossing.
    var facingCameraWidth = Double(HandPose.facingCameraWidth)
    /// Index past middle (palm widths) to engage and release crossed fingers.
    var crossEngage = 0.3
    var crossRelease = 0.15
    /// Thumb-to-index distance on both hands to engage and release two-hand zoom.
    var twoHandPinchEngage = 0.5
    var twoHandPinchRelease = 0.7
    /// Sideways knuckle travel in frame units within `swipeWindow` for a two-finger flick.
    var swipeDistance = 0.035
    /// Minimum visible finger length (palm widths) before a pinch or pointing direction can start.
    var minimumFingerLength = 0.5
    /// Seconds a non-dragging click may sit half-open before releasing.
    var halfOpenRelease: TimeInterval = 0.15
    /// Seconds a fist must hold in scroll mode to exit.
    var fistExitHold: TimeInterval = 0.2
    /// Knuckle travel from neutral (frame units) that scrolls nothing.
    var scrollDeadZone = 0.02
    /// Hand scale (wrist to index knuckle, frame units) at which the automatic box equals settings.
    var referenceHandScale = Double(FramePipeline.referenceHandScale)
    /// Optional per-finger pinch overrides keyed by `Trigger.rawValue` (e.g. `"indexPinch"`).
    /// Nil/missing entries inherit the global `Settings.pinchEngage` / `Settings.pinchRelease`.
    var perFingerPinch: [String: FingerPinch] = [:]

    func pinchEngage(for trigger: Trigger, fallback: CGFloat) -> CGFloat {
        guard let custom = perFingerPinch[trigger.rawValue] else { return fallback }
        return CGFloat(custom.engage)
    }

    func pinchRelease(for trigger: Trigger, fallback: CGFloat) -> CGFloat {
        guard let custom = perFingerPinch[trigger.rawValue] else { return fallback }
        return CGFloat(custom.release)
    }

    mutating func setFingerPinch(_ trigger: Trigger, engage: Double, release: Double? = nil) {
        let gap = release ?? (engage + 0.2)
        perFingerPinch[trigger.rawValue] = FingerPinch(engage: engage, release: gap).normalized()
    }

    func normalized() -> TrackingThresholds {
        var copy = self
        copy.openHandThumbOut = max(0.15, min(0.8, openHandThumbOut))
        copy.pointingThumbOut = max(0.2, min(0.85, pointingThumbOut))
        copy.facingCameraWidth = max(0.2, min(0.6, facingCameraWidth))
        copy.crossEngage = max(0.15, min(0.7, crossEngage))
        copy.crossRelease = max(0.05, min(copy.crossEngage - 0.05, crossRelease))
        copy.twoHandPinchEngage = max(0.25, min(0.75, twoHandPinchEngage))
        copy.twoHandPinchRelease = max(copy.twoHandPinchEngage + 0.1, min(1.0, twoHandPinchRelease))
        copy.swipeDistance = max(0.015, min(0.12, swipeDistance))
        copy.minimumFingerLength = max(0.2, min(0.9, minimumFingerLength))
        copy.halfOpenRelease = max(0.05, min(0.6, halfOpenRelease))
        copy.fistExitHold = max(0.08, min(0.6, fistExitHold))
        copy.scrollDeadZone = max(0.005, min(0.08, scrollDeadZone))
        copy.referenceHandScale = max(0.1, min(0.5, referenceHandScale))
        for key in copy.perFingerPinch.keys {
            copy.perFingerPinch[key] = copy.perFingerPinch[key]?.normalized()
        }
        return copy
    }
}
