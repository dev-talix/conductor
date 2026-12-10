import SwiftUI

struct TrackingSettingsView: View {
    @ObservedObject var preferences: Preferences
    let calibrate: () -> Void

    var body: some View {
        Form {
            Section("Pointer") {
                Picker("Cursor moves", selection: $preferences.settings.pointerMode) {
                    ForEach(Preferences.PointerMode.allCases) { Text($0.title).tag($0) }
                }
                SettingSlider(title: "Slow-move speed", value: $preferences.settings.slowMoveSpeed, range: 0.1...1.0, format: "%.0f%%", scale: 100)
                    .disabled(preferences.settings.pointerMode != .absolute)
                Caption("To where your hand is: slow, careful moves carry the cursor this much of the usual distance, so small targets are easier to hit. Quick moves go the full distance and bring the cursor back in line with your hand. 100% turns this off.")
                SettingSlider(title: "Trackpad speed", value: $preferences.settings.trackpadSpeed, range: 0.3...3.0, format: "%.1fx")
                    .disabled(preferences.settings.pointerMode != .relative)
                Toggle("Hold other hand open as a clutch", isOn: $preferences.settings.relativeClutch)
                    .disabled(preferences.settings.pointerMode != .relative)
                Caption("Like a trackpad: the cursor moves by how far your hand moves, faster when you move faster. Hold your other hand open (or bind a clutch gesture) to freeze the cursor while you reposition your hand comfortably.")
            }
            Section("Control box") {
                SettingSlider(title: "Width", value: $preferences.settings.boxWidth, range: 0.15...1.0, format: "%.0f%%", scale: 100)
                Toggle("Match the shape of your screens", isOn: $preferences.settings.matchScreenShape)
                SettingSlider(title: "Height", value: $preferences.settings.boxHeight, range: 0.15...1.0, format: "%.0f%%", scale: 100)
                    .disabled(preferences.settings.matchScreenShape)
                SettingSlider(title: "Vertical offset", value: $preferences.settings.boxOffsetY, range: -0.3...0.3, format: "%+.0f%%", scale: 100)
                Toggle("Mirror camera (hand right = cursor right)", isOn: $preferences.settings.mirrored)
                HStack {
                    Text(preferences.settings.calibratedBox == nil ? "Automatic box" : "Using your calibrated reach")
                    Spacer()
                    if preferences.settings.calibratedBox != nil {
                        Button("Use automatic") { preferences.settings.calibratedBox = nil }
                    }
                    Button("Calibrate…", action: calibrate)
                }
                Caption("Calibrating measures the area you can comfortably reach and uses it as the box, replacing the size, shape, and camera-position settings. The dashed box in the preview maps to your screens, and you can drag it there: inside to move it, a corner to resize it. That saves it like a calibration. Smaller means less arm travel but coarser aim. Matching the shape keeps up-down and left-right moves at the same speed, which matters most for stacked screens. The box only places the cursor; scrolling and the hand signs work anywhere the camera sees your hand.")
            }
            Section("Feel") {
                SettingSlider(title: "Smoothing cutoff", value: $preferences.settings.smoothing, range: 0.1...3.0, format: "%.1f Hz")
                Caption("Lower is steadier but laggier. 0.6 is a good start; go down to 0.3 if the cursor still shivers.")
                SettingSlider(title: "Pinch engage", value: Binding(get: { preferences.settings.pinchEngage },
                                                                    set: { preferences.settings.setPinchEngage($0) }),
                              range: 0.15...0.6, format: "%.2f")
                SettingSlider(title: "Pinch release", value: Binding(get: { preferences.settings.pinchRelease },
                                                                     set: { preferences.settings.setPinchRelease($0) }),
                              range: 0.3...0.9, format: "%.2f")
                Caption("Thumb-to-index distance in hand widths. Release must stay above engage or clicks will chatter.")
                SettingSlider(title: "Click dead zone", value: $preferences.settings.pinchDeadZone, range: 0.005...0.05, format: "%.1f%%", scale: 100)
                Caption("How far your hand can drift during a pinch before a click becomes a drag. Raise it if clicks keep turning into small drags.")
                Picker("Scroll by", selection: $preferences.settings.scrollStyle) {
                    ForEach(Preferences.ScrollStyle.allCases) { Text($0.title).tag($0) }
                }
                Caption("Hold your hand off centre: make a fist (or raise two fingers), then hold your hand above where it was to scroll down the page, or below to scroll up. Farther is faster, and letting go stops (after a long hold, see below). Nothing moves when you bring your hand back. Move your hand: the page follows your hand instead, like a trackpad.")
                SettingSlider(title: "Scroll speed", value: $preferences.settings.scrollGain, range: 0.2...3.0, format: "%.1fx")
                Toggle("Keep scrolling after you let go", isOn: $preferences.settings.momentumScroll)
                Caption("Hold your hand off centre: after 5 seconds scrolling one way the ring turns green, and opening your hand then keeps the page moving at that speed so you can rest it. Make a fist or click to stop, or raise your hand again once it has been out of view for a couple of seconds. Bring your hand back to where it started before letting go and the page stops. Move your hand: a flick coasts and slows to a stop.")
            }
            Section("Zoom") {
                Picker("Send zoom as", selection: $preferences.settings.zoomWithKeys) {
                    Text("Cmd + scroll wheel").tag(false)
                    Text("Cmd + / Cmd - keys").tag(true)
                }
                .pickerStyle(.radioGroup)
            }
            Section {
                if preferences.settings.thresholds != TrackingThresholds() {
                    HStack {
                        Text("Personalized thresholds from Check Gestures are active.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset thresholds") {
                            preferences.settings.thresholds = TrackingThresholds()
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Reset to defaults") { preferences.resetToDefaults() }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct DisplaySettingsView: View {
    @ObservedObject var preferences: Preferences
    let calibrateLook: () -> Void

    var body: some View {
        Form {
            Section("Displays") {
                Picker("Hand controls", selection: $preferences.settings.displayMode) {
                    ForEach(Preferences.DisplayMode.allCases) { Text($0.title).tag($0) }
                }
                Caption("All displays stretches the control box across every monitor, and Main display only keeps it on one. Display under the cursor locks onto the screen the cursor is on each time your hand comes back into view. Display you're looking at puts the box on whichever screen your head is turned toward.")
                if preferences.settings.displayMode == .lookedAt, preferences.settings.lookModel == nil {
                    Caption("This mode needs look calibration first. Until then the box stays on one display.")
                }
                LabeledContent("Looking") {
                    HStack {
                        Text(lookStatus).foregroundStyle(.secondary)
                        Spacer()
                        Button("Forget") { preferences.settings.lookModel = nil }
                            .disabled(preferences.settings.lookModel == nil)
                        Button("Calibrate Look…", action: calibrateLook)
                    }
                }
                Caption("Calibrating walks a dot around the corners of each screen and measures where your head points. Run it once from each place you usually sit: further back your head moves less and your eyes do more, so one pass can't cover both. Do it again if you move the camera or the screens. Forget drops every pass. Switch display (the pointing sign by default) moves the box to another screen by hand.")
            }
            Section("Camera position") {
                CameraPlacementView(preferences: preferences)
                Caption("The control box is laid out the way your screens sit around the camera. Reach toward a screen and the cursor goes there, whether your screens are side by side or stacked.")
            }
        }
        .formStyle(.grouped)
    }

    private var lookStatus: String {
        guard let model = preferences.settings.lookModel, let pass = model.passes.first else { return "Not calibrated" }
        let distances = model.passes.count == 1 ? "1 distance" : "\(model.passes.count) distances"
        return "Calibrated at \(distances) for \(pass.targets.count) displays"
    }
}
