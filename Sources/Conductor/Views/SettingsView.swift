import SwiftUI

struct TrackingSettingsView: View {
    @ObservedObject var preferences: Preferences
    let calibrate: () -> Void
    @State private var showAdvanced = false

    var body: some View {
        Form {
            Section("Pointer") {
                Picker("Cursor moves", selection: $preferences.settings.pointerMode) {
                    ForEach(Preferences.PointerMode.allCases) { Text($0.title).tag($0) }
                }
                if preferences.settings.pointerMode == .absolute {
                    SettingSlider(title: "Fine aiming speed", value: $preferences.settings.slowMoveSpeed, range: 0.1...1.0, format: "%.0f%%", scale: 100)
                    Caption("Slow, careful moves carry the cursor this fraction of the usual distance so small targets are easier to hit. Quick moves catch right back up. 100% turns this off.")
                } else {
                    SettingSlider(title: "Trackpad speed", value: $preferences.settings.trackpadSpeed, range: 0.3...3.0, format: "%.1fx")
                    Toggle("Hold other hand open as a clutch", isOn: $preferences.settings.relativeClutch)
                    Caption("Moves the cursor like a trackpad. Hold your other hand open (or bind a clutch gesture) to freeze the cursor while you reposition your hand comfortably.")
                }
            }
            Section("Arm reach") {
                let calibrated = preferences.settings.calibratedBox != nil
                SettingSlider(title: "Reach width", value: $preferences.settings.boxWidth, range: 0.15...1.0, format: "%.0f%%", scale: 100)
                    .disabled(calibrated)
                Toggle("Match the shape of your screens", isOn: $preferences.settings.matchScreenShape)
                    .disabled(calibrated)
                HStack {
                    Text(calibrated ? "Using calibrated reach" : "Automatic reach box")
                    Spacer()
                    if calibrated {
                        Button("Use automatic") { preferences.settings.calibratedBox = nil }
                    }
                    Button("Calibrate…", action: calibrate)
                }
                Caption(calibrated
                    ? "Your calibrated reach box overrides reach width, screen shape, box height, and vertical offset. Click Use automatic to adjust those sliders again."
                    : "Smaller values (down to 15%) let you aim from a desk-resting hand with minimal arm travel; larger values give finer control.")
            }
            Section("Comfort") {
                Picker("Pointer steadiness", selection: Binding(
                    get: { TrackingComfort.Steadiness.nearest(to: preferences.settings.smoothing) },
                    set: { preferences.settings.smoothing = $0.smoothingHz }
                )) {
                    ForEach(TrackingComfort.Steadiness.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Click ease", selection: Binding(
                    get: { TrackingComfort.ClickEase.nearest(to: preferences.settings.pinchEngage) },
                    set: { $0.apply(to: &preferences.settings) }
                )) {
                    ForEach(TrackingComfort.ClickEase.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if !preferences.settings.thresholds.perFingerPinch.isEmpty {
                    Caption("Personalized per-finger pinch thresholds from Check Gestures are active and override Click ease for calibrated fingers. Reset thresholds below to return to global pinch settings.")
                }
                SettingSlider(title: "Scroll speed", value: $preferences.settings.scrollGain, range: 0.2...3.0, format: "%.1fx")
                Caption("Pick a quick feel above, or open Advanced fine-tuning below to adjust exact smoothing Hz, pinch distances, and dead zones.")
            }
            Section {
                let calibrated = preferences.settings.calibratedBox != nil
                DisclosureGroup("Advanced fine-tuning", isExpanded: $showAdvanced) {
                    SettingSlider(title: "Box height", value: $preferences.settings.boxHeight, range: 0.15...1.0, format: "%.0f%%", scale: 100)
                        .disabled(calibrated || preferences.settings.matchScreenShape)
                    SettingSlider(title: "Vertical offset", value: $preferences.settings.boxOffsetY, range: -0.3...0.3, format: "%+.0f%%", scale: 100)
                        .disabled(calibrated)
                    Toggle("Mirror camera (hand right = cursor right)", isOn: $preferences.settings.mirrored)
                    SettingSlider(title: "Smoothing cutoff", value: $preferences.settings.smoothing, range: 0.1...3.0, format: "%.1f Hz")
                    SettingSlider(title: "Pinch engage", value: Binding(get: { preferences.settings.pinchEngage },
                                                                        set: { preferences.settings.setPinchEngage($0) }),
                                  range: 0.15...0.6, format: "%.2f")
                    SettingSlider(title: "Pinch release", value: Binding(get: { preferences.settings.pinchRelease },
                                                                         set: { preferences.settings.setPinchRelease($0) }),
                                  range: 0.3...0.9, format: "%.2f")
                    Caption("Thumb-to-fingertip distance in hand widths. Release stays above engage so clicks do not chatter.")
                    SettingSlider(title: "Click dead zone", value: $preferences.settings.pinchDeadZone, range: 0.005...0.05, format: "%.1f%%", scale: 100)
                    Picker("Scroll by", selection: $preferences.settings.scrollStyle) {
                        ForEach(Preferences.ScrollStyle.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Keep scrolling after you let go", isOn: $preferences.settings.momentumScroll)
                    Picker("Send zoom as", selection: $preferences.settings.zoomWithKeys) {
                        Text("Cmd + scroll wheel").tag(false)
                        Text("Cmd + / Cmd - keys").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                }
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
