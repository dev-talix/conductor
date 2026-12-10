import SwiftUI

struct HandsSettingsView: View {
    @ObservedObject var preferences: Preferences
    var hotKeyError: () -> String? = { nil }
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var loginError: String?

    var body: some View {
        Form {
            if let locationWarning = AppLocation.warning() {
                Section("App location") {
                    Text(locationWarning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("Startup & hotkey") {
                Toggle("Launch Conductor at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in
                        loginError = LaunchAtLogin.setEnabled(enabled)
                        launchAtLogin = LaunchAtLogin.isEnabled
                    }
                ))
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Caption(LaunchAtLogin.statusDescription)
                }
                Toggle("Start tracking automatically on launch", isOn: $preferences.settings.startTrackingOnLaunch)
                Caption("Begins camera tracking as soon as Conductor opens (after initial setup), so hands-free users do not need a mouse to start.")
                LabeledContent("Toggle tracking shortcut") {
                    HStack(spacing: 8) {
                        ShortcutRecorder(shortcut: $preferences.settings.toggleHotKey, requireGlobalShortcut: true)
                        if preferences.settings.toggleHotKey != HotKey.defaultShortcut {
                            Button("Default") { preferences.settings.toggleHotKey = HotKey.defaultShortcut }
                        }
                    }
                }
                if let error = hotKeyError() {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Caption("Turns camera tracking on or off from any app. Bind a gesture to Pause / resume in the Gestures tab to pause without turning the camera off.")
                }
            }
            Section("Accessibility profiles") {
                let active = Preset.matching(preferences.settings)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                    ForEach(Preset.allCases) { preset in
                        let selected = active == preset
                        Button {
                            preset.apply(to: &preferences.settings)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: preset.symbolName)
                                    .foregroundStyle(selected ? .white : .accentColor)
                                Text(preset.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .padding(.horizontal, 8)
                            .foregroundStyle(selected ? .white : .primary)
                            .background(selected ? Color.accentColor : Color.primary.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(preset.summary)
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                if let active {
                    Caption("\(active.title): \(active.summary) Profiles adjust smoothing, aiming speed, pinch range, click dead zone, dwell click, box size, target magnetism, Action Bar, and pause corner while keeping your gesture bindings and calibrations.")
                } else {
                    Caption("Custom settings active. Picking any profile sets smoothing, aiming speed, pinch range, click dead zone, dwell click, box size, target magnetism, Action Bar, and pause corner while keeping your gesture bindings and calibrations.")
                }
            }
            Section("Main hand") {
                Picker("Cursor follows", selection: $preferences.settings.mainHand) {
                    ForEach(GestureRecognizer.MainHand.allCases) { Text($0.title).tag($0) }
                }
                Caption("With both hands in view, this one moves the cursor. The other only joins in for two-hand gestures.")
            }
            Section("Taking control") {
                Toggle("Hold an open hand still to take control", isOn: $preferences.settings.requireReadyPose)
                Caption("Keeps the cursor from following your hand while you type, talk, or reach for a drink. Hold a flat, open hand still for half a second to take control. Drop your hand out of view for a couple of seconds to give it back.")
                Toggle("Yield to physical mouse or trackpad", isOn: $preferences.settings.yieldToPhysicalInput)
                Toggle("Also yield while typing on a keyboard", isOn: $preferences.settings.yieldOnTyping)
                    .disabled(!preferences.settings.yieldToPhysicalInput)
                SettingSlider(title: "Yield pause", value: $preferences.settings.physicalYieldSeconds, range: 0.5...6.0, format: "%.1f s")
                    .disabled(!preferences.settings.yieldToPhysicalInput)
                Caption("Automatically yields hand control for a few seconds whenever you touch your trackpad, mouse, or keyboard so Conductor never fights direct hardware input.")
            }
            Section("Dwell click") {
                Toggle("Click by holding the cursor still", isOn: $preferences.settings.dwellClick)
                Picker("Dwell action", selection: $preferences.settings.dwellAction) {
                    ForEach(Settings.DwellAction.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!preferences.settings.dwellClick)
                Toggle("Return to Left click after 2× click, right click, or sticky drag", isOn: $preferences.settings.dwellResetToLeftClick)
                    .disabled(!preferences.settings.dwellClick)
                SettingSlider(title: "Hold time", value: $preferences.settings.dwellTime, range: 0.4...2.0, format: "%.1f s")
                    .disabled(!preferences.settings.dwellClick)
                SettingSlider(title: "Wobble allowed", value: $preferences.settings.dwellRadius, range: 0.005...0.05, format: "%.1f%%", scale: 100)
                    .disabled(!preferences.settings.dwellClick)
                Caption("For when pinching is hard or tiring. Hold the cursor still to perform the selected action, then move away before the next one.")
            }
            Section("Assistive controls") {
                Toggle("Target magnetism (snap gently to small buttons)", isOn: $preferences.settings.targetMagnetism)
                SettingSlider(title: "Snap strength", value: $preferences.settings.magnetStrength, range: 0.1...1.0, format: "%.0f%%", scale: 100)
                    .disabled(!preferences.settings.targetMagnetism)
                Caption("Uses macOS Accessibility on a background queue to gently steady slow pointer movement over buttons, links, checkboxes, and window controls without pulling during drags or fast moves.")
                Toggle("Show floating Action Bar while tracking", isOn: $preferences.settings.showActionBar)
                Caption("A non-activating floating bar for one-tap or dwell access to double-click, right-click, sticky drag, scroll mode, Dictation, on-screen keyboard, Undo, and pause.")
                Picker("Hands-free pause corner", selection: $preferences.settings.hotCornerPause) {
                    ForEach(Settings.HotCorner.allCases) { Text($0.title).tag($0) }
                }
                Caption("Push your hand slightly past this corner of your control box for 0.8 seconds to pause or resume hands-free (without overlapping menu bars or window buttons).")
            }
            Section("Feedback") {
                Toggle("Show a ring around the cursor", isOn: $preferences.settings.showCursorRing)
                Caption("The ring fills as a pinch closes, counts down a dwell click, and shows the ready pose. It flashes when a click lands.")
                Toggle("Play sounds", isOn: $preferences.settings.soundCues)
                Caption("A tick on every click, and a tone when Conductor takes control, gives it back, or pauses. With VoiceOver on, these moments are also announced.")
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = LaunchAtLogin.isEnabled }
    }
}
