import Foundation

/// Goal-oriented one-click starting points. Each sets a curated set of tracking and assistive
/// preferences without altering custom gesture bindings, app profiles, or calibrations. Applying
/// `.standard` restores every preset-controlled field back to `Settings()`.
enum Preset: String, CaseIterable, Identifiable {
    case standard, dwellOnly, steady, lowEffort, large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .dwellOnly: return "No-Pinch / Dwell"
        case .steady: return "Tremor / Steady"
        case .lowEffort: return "Low-Effort / RSI"
        case .large: return "Bigger movements"
        }
    }

    var symbolName: String {
        switch self {
        case .standard: return "hand.raised"
        case .dwellOnly: return "cursorarrow.click.badge.clock"
        case .steady: return "scope"
        case .lowEffort: return "figure.seated.side.right"
        case .large: return "arrow.up.left.and.arrow.down.right"
        }
    }

    var tagline: String {
        switch self {
        case .standard: return "Everyday pointing and pinching"
        case .dwellOnly: return "Zero pinching, dwell click + Action Bar"
        case .steady: return "Heavy smoothing and wide aim tolerance"
        case .lowEffort: return "Minimal wrist travel from a resting hand"
        case .large: return "Wider arm reach and easier pinches"
        }
    }

    var summary: String {
        switch self {
        case .standard:
            return "Balanced defaults for pointing, pinching, target magnetism, and physical-input yield."
        case .dwellOnly:
            return "For hands-free control without pinching: dwell click, floating Action Bar, strong target magnetism, and top-right hot-corner pause."
        case .steady:
            return "For tremor or shaky hands: heavier smoothing, gentle slow-move aim, strong target magnetism, wider click dead zone and pinch gap, and dwell click with extra wobble allowed."
        case .lowEffort:
            return "For RSI or desk-resting hands: compact micro-reach box (25%), gentler pinch, target magnetism, floating Action Bar for sticky drag and dictation, and top-right pause corner."
        case .large:
            return "For limited fine finger control: a bigger control box, an easier pinch, target magnetism, and dwell click so pinching is optional."
        }
    }

    /// Sets this preset's knobs. Standard is `Settings()`; every other preset starts from it and
    /// writes the exact same set of fields so applying `.standard` always undoes any other preset.
    func apply(to settings: inout Settings) {
        var p = Settings()
        switch self {
        case .standard:
            break
        case .dwellOnly:
            p.smoothing = 0.45
            p.slowMoveSpeed = 0.3
            p.dwellClick = true
            p.dwellTime = 0.8
            p.dwellRadius = 0.02
            p.dwellAction = .leftClick
            p.dwellResetToLeftClick = true
            p.targetMagnetism = true
            p.magnetStrength = 0.6
            p.showActionBar = true
            p.hotCornerPause = .topRight
        case .steady:
            p.smoothing = 0.3
            p.slowMoveSpeed = 0.25
            p.setPinchEngage(0.3)
            p.setPinchRelease(0.6)
            p.pinchDeadZone = 0.05
            p.dwellClick = true
            p.dwellTime = 1.0
            p.dwellRadius = 0.03
            p.targetMagnetism = true
            p.magnetStrength = 0.65
        case .lowEffort:
            p.smoothing = 0.45
            p.slowMoveSpeed = 0.4
            p.setPinchEngage(0.42)
            p.setPinchRelease(0.64)
            p.pinchDeadZone = 0.045
            p.boxWidth = 0.25
            p.boxHeight = 0.25
            p.targetMagnetism = true
            p.magnetStrength = 0.55
            p.showActionBar = true
            p.hotCornerPause = .topRight
        case .large:
            p.setPinchEngage(0.45)
            p.setPinchRelease(0.7)
            p.pinchDeadZone = 0.045
            p.dwellClick = true
            p.dwellTime = 1.0
            p.dwellRadius = 0.025
            p.boxWidth = 0.85
            p.targetMagnetism = true
            p.magnetStrength = 0.5
        }
        settings.smoothing = p.smoothing
        settings.slowMoveSpeed = p.slowMoveSpeed
        settings.setPinchEngage(p.pinchEngage)
        settings.setPinchRelease(p.pinchRelease)
        settings.pinchDeadZone = p.pinchDeadZone
        settings.dwellClick = p.dwellClick
        settings.dwellTime = p.dwellTime
        settings.dwellRadius = p.dwellRadius
        settings.dwellAction = p.dwellAction
        settings.dwellResetToLeftClick = p.dwellResetToLeftClick
        settings.boxWidth = p.boxWidth
        settings.boxHeight = p.boxHeight
        settings.targetMagnetism = p.targetMagnetism
        settings.magnetStrength = p.magnetStrength
        settings.showActionBar = p.showActionBar
        settings.hotCornerPause = p.hotCornerPause
        settings.requireReadyPose = p.requireReadyPose
    }

    /// Returns the preset whose knobs match `settings`, or nil if the user customized them.
    static func matching(_ settings: Settings) -> Preset? {
        for preset in Self.allCases {
            var candidate = settings
            preset.apply(to: &candidate)
            if candidate == settings { return preset }
        }
        return nil
    }
}

/// Plain-English comfort presets backed directly by `Settings` numeric fields (no duplicate state),
/// letting newcomers tune steadiness and click ease without thinking about Hz or hand-width decimals.
enum TrackingComfort {
    enum Steadiness: String, CaseIterable, Identifiable {
        case extraSteady, steady, balanced, snappy
        var id: String { rawValue }
        var title: String {
            switch self {
            case .extraSteady: return "Extra steady"
            case .steady: return "Steady"
            case .balanced: return "Balanced"
            case .snappy: return "Snappy"
            }
        }
        var smoothingHz: Double {
            switch self {
            case .extraSteady: return 0.2
            case .steady: return 0.35
            case .balanced: return 0.6
            case .snappy: return 1.2
            }
        }
        static func nearest(to smoothing: Double) -> Steadiness {
            allCases.min { abs($0.smoothingHz - smoothing) < abs($1.smoothingHz - smoothing) } ?? .balanced
        }
    }

    enum ClickEase: String, CaseIterable, Identifiable {
        case firm, standard, gentle
        var id: String { rawValue }
        var title: String {
            switch self {
            case .firm: return "Firm"
            case .standard: return "Standard"
            case .gentle: return "Gentle"
            }
        }
        var engage: Double {
            switch self {
            case .firm: return 0.28
            case .standard: return 0.35
            case .gentle: return 0.44
            }
        }
        var release: Double {
            switch self {
            case .firm: return 0.50
            case .standard: return 0.55
            case .gentle: return 0.66
            }
        }
        func apply(to settings: inout Settings) {
            settings.setPinchEngage(engage)
            settings.setPinchRelease(release)
        }
        static func nearest(to engage: Double) -> ClickEase {
            allCases.min { abs($0.engage - engage) < abs($1.engage - engage) } ?? .standard
        }
    }
}

/// Gesture bindings for one app, used while that app is frontmost.
struct AppProfile: Codable, Equatable, Identifiable {
    var bundleID: String
    var name: String
    var map: GestureMap
    var id: String { bundleID }
}
