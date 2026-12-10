import CoreGraphics
import Foundation

/// Every user-tunable knob and its default. `Settings()` is the only place a default is written
/// down. Preferences stores one of these; the frame pipeline, the gesture check and the tests read
/// one directly.
struct Settings: Codable, Equatable, Sendable {
    var boxWidth = 0.6
    var boxHeight = 0.5
    var boxOffsetY = 0.05
    var mirrored = true
    var smoothing = 0.6
    /// Thumb-to-fingertip distances in hand widths. Change them with setPinchEngage and
    /// setPinchRelease, which keep release at least `minimumPinchGap` above engage.
    private(set) var pinchEngage = 0.35
    private(set) var pinchRelease = 0.55
    var scrollGain = 1.0
    var zoomWithKeys = false
    var displayMode = DisplayMode.all
    var gestureMap = GestureMap.standard
    var matchScreenShape = true
    var mainHand = MainHand.right
    var requireReadyPose = true
    var dwellClick = false
    var dwellTime = 0.8
    /// Action fired when holding the cursor still in dwell mode.
    var dwellAction = DwellAction.leftClick
    /// Automatically return `dwellAction` to left click after one double-click, right-click, or sticky drag.
    var dwellResetToLeftClick = true
    /// Gently pull slow cursor movement toward compact interactive UI controls via Accessibility.
    var targetMagnetism = true
    /// Pull strength for Accessibility target magnetism (0 = off, 1 = strong).
    var magnetStrength = 0.45
    /// Show the non-activating floating assistive action bar for one-tap/dwell clicks, scroll, dictation, and pause.
    var showActionBar = false
    /// Optional screen corner where holding your hand for 0.8 s pauses or resumes hand control completely hands-free.
    var hotCornerPause = HotCorner.none
    /// Opt-in: in trackpad (relative) mode, holding your other hand open acts as a clutch to reposition without moving the cursor.
    var relativeClutch = false
    var showCursorRing = true
    var showHandMap = false
    var soundCues = false
    /// Record numerical gesture logs locally in ~/Library/Logs/Conductor while tracking runs.
    var recordLogs = false
    /// Send finished gesture logs and check reports to the developer (see LogUploader). Off keeps
    /// them on this Mac.
    var uploadLogs = false
    /// Start tracking automatically as soon as Conductor launches.
    var startTrackingOnLaunch = false
    /// Global shortcut that toggles tracking on or off from any app.
    var toggleHotKey = HotKey.defaultShortcut
    /// Yield hand pointer control briefly whenever the user moves a physical mouse/trackpad or types.
    var yieldToPhysicalInput = true
    /// Also yield briefly when typing on a physical keyboard.
    var yieldOnTyping = true
    /// Seconds to yield hand control after physical mouse/trackpad or keyboard input.
    var physicalYieldSeconds = 2.5
    var pointerMode = PointerMode.absolute
    var trackpadSpeed = 1.0
    /// How far slow moves carry the cursor in the absolute mode, as a fraction. 1 turns it off.
    var slowMoveSpeed = 0.35
    var momentumScroll = true
    var scrollStyle = ScrollStyle.lever
    /// Nil means automatic: see CameraCapture.preferredDevice.
    var cameraDeviceID: String?
    /// Capture resolution: 480p preserves wider vertical FOV on 4:3 sensors; 720p improves finger detail.
    var cameraResolution = CameraResolution.standard480p
    /// Opt-in: negotiate up to 60 fps when supported by the selected camera and resolution.
    var preferHighFrameRate = false
    /// Focus Vision's hand detector on a padded crop around tracked hands (recommended at 720p).
    var dynamicROICrop = false
    /// Apply lightweight temporal smoothing and 2-frame occluded tip carry before gesture recognition.
    var preRecognitionSmoothing = true
    var powerSaving = true
    /// A box measured by calibration, in Vision space. Overrides the automatic layout when set.
    var calibratedBox: CGRect?
    /// Frame units the hand may move with a click held before it becomes a drag. Nikhil's hand
    /// drifted up to 0.033 over a firm pinch held one to three seconds in recorded logs, and at
    /// 0.012 those clicks dragged. Deliberate drags passed 0.04 within a quarter second.
    var pinchDeadZone = 0.035
    var dwellRadius = 0.015
    /// Per-app gesture maps, keyed by bundle identifier.
    var appProfiles: [String: AppProfile] = [:]
    /// Nil means automatic: see CameraPlacement.resolve.
    var cameraPlacement: CameraPlacement?
    /// Centralized per-user gesture thresholds and optional per-finger pinch overrides.
    var thresholds = TrackingThresholds()
    /// Head angles per display from look calibration. Nil until calibrated; `lookedAt` needs it.
    var lookModel: LookModel?

    /// Release below engage + this makes clicks chatter.
    static let minimumPinchGap = 0.1

    /// Moving engage up pushes release up with it.
    mutating func setPinchEngage(_ engage: Double) {
        pinchEngage = engage
        if pinchRelease < engage + Self.minimumPinchGap { pinchRelease = engage + Self.minimumPinchGap }
    }

    /// Moving release down pushes engage down with it.
    mutating func setPinchRelease(_ release: Double) {
        pinchRelease = release
        if pinchEngage > release - Self.minimumPinchGap { pinchEngage = release - Self.minimumPinchGap }
    }

    /// The click dead zone's default before recorded clicks showed it turning them into drags.
    /// The blob stores every key, so a copy saved back then still holds it.
    static let retiredPinchDeadZone = 0.012

    /// Repairs what a stored copy may get wrong: a pinch gap that's too small, gesture maps
    /// saved before newer triggers existed (they get those triggers' defaults), a calibrated box
    /// the hand can't cover (see ControlBox.fitted; the automatic box stands in), and a click dead
    /// zone still at its retired default.
    func normalized() -> Settings {
        var settings = self
        settings.setPinchEngage(pinchEngage)
        settings.boxWidth = max(0.15, min(1.0, boxWidth))
        settings.boxHeight = max(0.15, min(1.0, boxHeight))
        settings.magnetStrength = max(0.0, min(1.0, magnetStrength))
        settings.calibratedBox = calibratedBox.flatMap(ControlBox.fitted)
        if pinchDeadZone == Self.retiredPinchDeadZone { settings.pinchDeadZone = Settings().pinchDeadZone }
        if !HotKey.isValidGlobalShortcut(settings.toggleHotKey) { settings.toggleHotKey = HotKey.defaultShortcut }
        settings.thresholds = settings.thresholds.normalized()
        settings.gestureMap.addMissingTriggers()
        for id in settings.appProfiles.keys { settings.appProfiles[id]?.map.addMissingTriggers() }
        return settings
    }

    /// Decodes stored settings over the defaults. Uses a fast single-pass decode when all keys
    /// match, falling back to key-by-key merge so adding or changing a setting never resets the
    /// rest. Nil if the data isn't a JSON object at all.
    init?(stored data: Data) {
        if let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            self = decoded
            return
        }
        guard let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defaults = try? JSONEncoder().encode(Settings()),
              var merged = try? JSONSerialization.jsonObject(with: defaults) as? [String: Any] else { return nil }
        func decode(_ object: [String: Any]) -> Settings? {
            (try? JSONSerialization.data(withJSONObject: object)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
        }
        for (key, value) in stored {
            var candidate = merged
            candidate[key] = value
            if decode(candidate) != nil { merged = candidate }
        }
        // Existing installs that predated `recordLogs` and had uploads enabled keep local
        // recording enabled so their consent choice isn't silently inverted.
        if stored["recordLogs"] == nil, stored["uploadLogs"] as? Bool == true {
            merged["recordLogs"] = true
        }
        guard let settings = decode(merged) else { return nil }
        self = settings
    }

    init() {}

    enum DisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
        /// The control box covers the union of every connected display.
        case all
        /// Each time the hand reappears, lock onto the display the cursor is on.
        case followCursor
        case main
        /// The whole box maps onto whichever display the head is turned toward (see LookPicker).
        case lookedAt

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return "All displays"
            case .followCursor: return "Display under the cursor"
            case .main: return "Main display only"
            case .lookedAt: return "Display you're looking at"
            }
        }
    }

    enum PointerMode: String, CaseIterable, Identifiable, Codable, Sendable {
        /// The cursor sits wherever the hand is inside the control box.
        case absolute
        /// The cursor moves by how far the hand moves, like a trackpad.
        case relative
        var id: String { rawValue }
        var title: String { self == .absolute ? "To where your hand is" : "Like a trackpad" }
    }

    /// How a held scroll trigger (fist, two fingers) turns the hand into scrolling.
    enum ScrollStyle: String, CaseIterable, Identifiable, Codable, Sendable {
        /// Hold the hand above or below where the trigger engaged; farther is faster. Letting go
        /// stops, unless the hold was long enough to cruise (see ScrollPolicy).
        case lever
        /// The page follows the hand's travel, and a flick can coast.
        case travel
        var id: String { rawValue }
        var title: String { self == .lever ? "Hold your hand off centre" : "Move your hand" }
    }

    /// Capture resolution preset. 480p is default because many webcams crop vertical FOV in 16:9.
    enum CameraResolution: String, CaseIterable, Identifiable, Codable, Sendable {
        case standard480p
        case hd720p

        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard480p: return "Standard (640×480, taller view)"
            case .hd720p: return "HD (1280×720, sharper fingers)"
            }
        }
    }

    /// Which action fires when holding the cursor still in Dwell mode.
    enum DwellAction: String, CaseIterable, Identifiable, Codable, Sendable {
        case leftClick, doubleClick, rightClick, dragLock, scrollMode, actionMenu
        var id: String { rawValue }
        var title: String {
            switch self {
            case .leftClick: return "Left click"
            case .doubleClick: return "Double click"
            case .rightClick: return "Right click"
            case .dragLock: return "Sticky drag"
            case .scrollMode: return "Scroll mode"
            case .actionMenu: return "Action bar"
            }
        }
        var shortTitle: String {
            switch self {
            case .leftClick: return "Click"
            case .doubleClick: return "2×"
            case .rightClick: return "Right"
            case .dragLock: return "Drag"
            case .scrollMode: return "Scroll"
            case .actionMenu: return "Menu"
            }
        }
    }

    /// Corner of the control box used for hands-free pause/resume.
    enum HotCorner: String, CaseIterable, Identifiable, Codable, Sendable {
        case none, topLeft, topRight, bottomLeft, bottomRight
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: return "Off"
            case .topLeft: return "Top left"
            case .topRight: return "Top right"
            case .bottomLeft: return "Bottom left"
            case .bottomRight: return "Bottom right"
            }
        }
    }

    /// Which hand drives the cursor when two are visible.
    enum MainHand: String, CaseIterable, Identifiable, Codable, Sendable {
        case right, left, either
        var id: String { rawValue }
        var title: String {
            switch self {
            case .right: return "Right hand"
            case .left: return "Left hand"
            case .either: return "Whichever hand comes first"
            }
        }
    }
}
