import CoreGraphics
import Foundation

/// Pure geometric target magnetism for assistive pointing. Gently pulls slow cursor motion toward
/// the center of compact interactive macOS controls (buttons, links, tabs, checkboxes, menu items)
/// while staying completely inert during drags, scrolls, zooms, click dead-zones, text fields, and
/// fast ballistic movement.
struct TargetMagnet {
    struct TargetSnapshot: Equatable, Sendable {
        var frame: CGRect
        var role: String
        var isTextInput: Bool
        var updatedAt: TimeInterval
    }

    struct Result: Equatable {
        var point: CGPoint
        var snappedFrame: CGRect?
        var overTextInput: Bool
    }

    /// Compact interactive roles that benefit from gentle center attraction.
    static let clickableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXTab",
        "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXDisclosureTriangle",
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXToolbarButton",
        "AXDockItem", "AXSegmentedControl", "AXIncrementor",
    ]

    /// Text-entry roles: reported for optional dictation awareness, never magnetically pulled so
    /// the user can place the text caret at any character inside the field.
    static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]

    /// Targets larger than this are containers or banners, not small buttons that need aim help.
    static let maxTargetWidth: CGFloat = 260
    static let maxTargetHeight: CGFloat = 120
    /// Soft halo around a target frame where attraction ramps smoothly from 0 to full strength.
    static let capturePadding: CGFloat = 16
    /// Below this cursor speed (points/sec), magnetism applies at full configured strength.
    static let fullAssistSpeed: CGFloat = 140
    /// Above this cursor speed (points/sec), magnetism drops to 0 so fast travel never feels sticky.
    static let cutoffSpeed: CGFloat = 420
    /// Cached AX snapshots older than this are ignored so stale frames from scrolled/closed windows
    /// never pull the cursor.
    static let maxTargetAge: TimeInterval = 0.35
    /// Cap maximum pull toward center even at strength = 1.0 so absolute-mode motion always escapes
    /// cleanly without sticking.
    static let maxPullFraction: CGFloat = 0.65

    private var lastPoint: CGPoint?
    private var lastTime: TimeInterval?

    mutating func reset() {
        lastPoint = nil
        lastTime = nil
    }

    mutating func apply(to point: CGPoint, at time: TimeInterval, target: TargetSnapshot?,
                        enabled: Bool, strength: CGFloat, suppressed: Bool) -> Result {
        let speed: CGFloat
        if let prev = lastPoint, let prevTime = lastTime, time > prevTime {
            speed = point.distance(to: prev) / CGFloat(time - prevTime)
        } else {
            speed = 0
        }
        lastPoint = point
        lastTime = time

        guard let target, time - target.updatedAt <= Self.maxTargetAge else {
            return Result(point: point, snappedFrame: nil, overTextInput: false)
        }
        let insideFrame = target.frame.contains(point)
        let overTextInput = target.isTextInput && insideFrame

        guard enabled, strength > 0, !suppressed, !target.isTextInput,
              Self.clickableRoles.contains(target.role),
              target.frame.width > 0, target.frame.height > 0,
              target.frame.width <= Self.maxTargetWidth,
              target.frame.height <= Self.maxTargetHeight else {
            return Result(point: point, snappedFrame: nil, overTextInput: overTextInput)
        }

        let halo = target.frame.insetBy(dx: -Self.capturePadding, dy: -Self.capturePadding)
        guard halo.contains(point) else {
            return Result(point: point, snappedFrame: nil, overTextInput: false)
        }

        let proximity: CGFloat
        if insideFrame {
            proximity = 1
        } else {
            let clampedX = point.x.clamped(to: target.frame.minX...target.frame.maxX)
            let clampedY = point.y.clamped(to: target.frame.minY...target.frame.maxY)
            let dist = hypot(point.x - clampedX, point.y - clampedY)
            let t = (1 - dist / Self.capturePadding).clamped(to: 0...1)
            proximity = t * t * (3 - 2 * t)
        }

        let speedFactor: CGFloat
        if speed <= Self.fullAssistSpeed {
            speedFactor = 1
        } else if speed >= Self.cutoffSpeed {
            speedFactor = 0
        } else {
            let t = ((Self.cutoffSpeed - speed) / (Self.cutoffSpeed - Self.fullAssistSpeed)).clamped(to: 0...1)
            speedFactor = t * t * (3 - 2 * t)
        }

        let weight = strength.clamped(to: 0...1) * proximity * speedFactor * Self.maxPullFraction
        guard weight > 0.001 else {
            return Result(point: point, snappedFrame: nil, overTextInput: false)
        }
        let center = CGPoint(x: target.frame.midX, y: target.frame.midY)
        let assisted = CGPoint(
            x: point.x + (center.x - point.x) * weight,
            y: point.y + (center.y - point.y) * weight
        )
        return Result(point: assisted, snappedFrame: weight >= 0.05 ? target.frame : nil, overTextInput: false)
    }
}
