import SwiftUI
import Combine
import AVFoundation
import ApplicationServices
import QuartzCore

/// Focused 4-step first-run wizard:
/// 1. Choose an accessibility profile & main hand
/// 2. Camera + Accessibility permissions and transparent opt-in diagnostics
/// 3. Screen placement, optional multi-display look calibration, and reach calibration
/// 4. Interactive live practice sandbox (take control, hit 3 targets, test scrolling)
struct SetupAssistantView: View {
    private enum Step: Int, CaseIterable {
        case profile = 1
        case permissions = 2
        case displays = 3
        case practice = 4

        var shortTitle: String {
            switch self {
            case .profile: return "Profile"
            case .permissions: return "Permissions"
            case .displays: return "Screens"
            case .practice: return "Practice"
            }
        }
    }

    @ObservedObject var preferences: Preferences
    @ObservedObject var state: TrackingState
    let uploads: Bool
    let calibrate: () -> Void
    let calibrateLook: () -> Void
    let startTracking: () -> Void
    let toggleScrollMode: () -> Void
    let done: () -> Void

    @State private var currentStep: Step = .profile
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var trusted = AXIsProcessTrusted()
    @State private var devices = CameraCapture.availableDevices()
    @State private var displays = DisplayLayout.current()
    @State private var practiceTookControl = false
    @State private var hitTargets: Set<Int> = []
    @State private var practicedScroll = false
    @State private var lastHandClickAt: TimeInterval = -.infinity
    @State private var targetHint: String?
    @State private var initialScrollBottomY: CGFloat?
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(preferences: Preferences, state: TrackingState, uploads: Bool,
         calibrate: @escaping () -> Void, calibrateLook: @escaping () -> Void,
         startTracking: @escaping () -> Void, toggleScrollMode: @escaping () -> Void,
         done: @escaping () -> Void) {
        self.preferences = preferences
        self.state = state
        self.uploads = uploads
        self.calibrate = calibrate
        self.calibrateLook = calibrateLook
        self.startTracking = startTracking
        self.toggleScrollMode = toggleScrollMode
        self.done = done
    }

    private var activePreset: Preset? {
        Preset.matching(preferences.settings)
    }

    private static let activeControlModes: Set<GestureRecognizer.Mode> = [
        .point, .drag, .scroll, .scrollMode, .zoom, .swipe,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch currentStep {
                    case .profile: profileStep
                    case .permissions: permissionsStep
                    case .displays: displaysStep
                    case .practice: practiceStep
                    }
                }
                .padding(24)
            }
            Divider()
            footer
        }
        .frame(width: 600, height: 660)
        .onReceive(tick) { _ in
            guard currentStep == .permissions || cameraStatus != .authorized || !trusted else { return }
            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
            trusted = AXIsProcessTrusted()
        }
        .onChange(of: currentStep) { _, step in
            if step == .practice {
                checkActiveControl(mode: state.mode)
            }
        }
        .onChange(of: state.mode) { _, newMode in
            checkActiveControl(mode: newMode)
        }
        .onChange(of: state.feedback.scrollDirection) { _, direction in
            if currentStep == .practice, state.isRunning, direction != 0,
               (state.mode == .scroll || state.mode == .scrollMode) {
                practicedScroll = true
            }
        }
        .onReceive(state.events) { event in
            if currentStep == .practice, state.isRunning, event == .tookControl {
                practiceTookControl = true
            }
        }
        .onReceive(state.clicks) { _ in
            lastHandClickAt = CACurrentMediaTime()
            targetHint = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in
            devices = CameraCapture.availableDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in
            devices = CameraCapture.availableDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = DisplayLayout.current()
        }
    }

    private func checkActiveControl(mode: GestureRecognizer.Mode) {
        if currentStep == .practice, state.isRunning, Self.activeControlModes.contains(mode) {
            practiceTookControl = true
        }
    }

    // MARK: - Header & Footer

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up Conductor").font(.title2.weight(.semibold))
                    Text("Step \(currentStep.rawValue) of \(Step.allCases.count): \(currentStep.shortTitle). You can revisit this anytime from the menu bar.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                ForEach(Step.allCases, id: \.rawValue) { step in
                    let isDone = stepComplete(step)
                    let isCurrent = step == currentStep
                    Button {
                        currentStep = step
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isDone ? "checkmark.circle.fill" : "\(step.rawValue).circle.fill")
                                .foregroundStyle(isDone ? .green : (isCurrent ? Color.accentColor : .secondary))
                            Text(step.shortTitle)
                                .font(.caption.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Step \(step.rawValue): \(step.shortTitle)")
                    .accessibilityValue(isDone ? "Done" : (isCurrent ? "Current" : ""))
                    .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var footer: some View {
        HStack {
            if currentStep != .profile {
                Button("Back") {
                    if let prev = Step(rawValue: currentStep.rawValue - 1) { currentStep = prev }
                }
            }
            Spacer()
            if currentStep != .practice {
                Button("Skip setup", action: done)
                    .foregroundStyle(.secondary)
                Button("Continue") {
                    if let next = Step(rawValue: currentStep.rawValue + 1) { currentStep = next }
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Finish Setup", action: done)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    // MARK: - Step 1: Profile

    private var profileStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose how you want to control your Mac")
                .font(.headline)
            Text("Pick a starting profile. Profiles set pointer smoothing, pinch range, dwell click, box size, target magnetism, Action Bar, and pause corner while keeping your gesture bindings and calibrations.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if activePreset == nil {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary)
                    Text("Custom settings are currently active. Continue to keep them, or pick a profile below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(spacing: 8) {
                ForEach(Preset.allCases) { preset in
                    let isSelected = activePreset == preset
                    Button {
                        preset.apply(to: &preferences.settings)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: preset.symbolName)
                                .font(.title3)
                                .frame(width: 26)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(preset.title).font(.headline)
                                    Text("· \(preset.tagline)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                Text(preset.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .padding(.top, 2)
                        }
                        .padding(12)
                        .background(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.10), lineWidth: isSelected ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }

            Divider().padding(.vertical, 4)

            HStack {
                Text("Main hand").font(.subheadline.weight(.medium))
                Spacer()
                Picker("Main hand", selection: $preferences.settings.mainHand) {
                    ForEach(GestureRecognizer.MainHand.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: 240)
            }
        }
    }

    // MARK: - Step 2: Permissions & Privacy

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            permissionCard(
                title: "Camera access",
                detail: "Vision tracks your hand on this Mac. Camera images and video are never saved or sent anywhere.",
                granted: cameraStatus == .authorized
            ) {
                switch cameraStatus {
                case .notDetermined:
                    Button("Allow camera access") {
                        Task {
                            _ = await CameraCapture.requestAccess()
                            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                        }
                    }
                case .authorized:
                    EmptyView()
                default:
                    Button("Open Camera settings") { open("Privacy_Camera") }
                }
                if devices.count > 1 {
                    CameraPicker("Camera", preferences: preferences, devices: devices)
                }
            }

            permissionCard(
                title: "Accessibility access",
                detail: "macOS requires Accessibility permission before Conductor can move the pointer, click, or gently snap to small buttons.",
                granted: trusted
            ) {
                if !trusted {
                    Button("Open Accessibility settings") {
                        _ = Permissions.accessibilityGranted(prompt: true)
                        open("Privacy_Accessibility")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Diagnostic logs (optional, off by default)", systemImage: "lock.shield")
                    .font(.headline)
                Text("Both local recording and log uploads are off by default. Turn them on only if you want numerical landmark logs for troubleshooting or improving tracking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Record numerical gesture logs on this Mac", isOn: Binding(
                    get: { preferences.settings.recordLogs || preferences.settings.uploadLogs },
                    set: { enabled in
                        preferences.settings.recordLogs = enabled
                        if !enabled { preferences.settings.uploadLogs = false }
                    }
                ))
                Toggle("Send anonymous finished logs to the developer", isOn: Binding(
                    get: { preferences.settings.uploadLogs },
                    set: { enabled in
                        preferences.settings.uploadLogs = enabled
                        if enabled { preferences.settings.recordLogs = true }
                    }
                ))
                .disabled(!uploads)
                if !uploads {
                    Text("This build has no upload server; local logs stay on this Mac.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        }
    }

    // MARK: - Step 3: Screens & Reach

    private var displaysStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Where your camera sits").font(.headline)
                Text("\(displaySummary) Click the screen your camera sits on so Conductor aligns the control box with your lens.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                CameraPlacementView(preferences: preferences)
            }

            Divider()

            if displays.count > 1 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Switch screens by looking (optional)").font(.headline)
                    Text("Follow a dot around each display for about eight seconds so Conductor learns your head angles for each monitor.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Calibrate Look", action: calibrateLook)
                            .disabled(cameraStatus != .authorized)
                        Text(lookText).foregroundStyle(.secondary).font(.caption)
                    }
                }
                Divider()
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("One display detected: multi-monitor look calibration is not needed.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Divider()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Calibrate comfortable reach (optional)").font(.headline)
                Text("Sit naturally, press Calibrate, and trace the edges of your comfortable hand reach for six seconds. Skip this to use the automatic control box.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Calibrate Reach", action: calibrate)
                        .disabled(cameraStatus != .authorized || isCalibrating)
                    if preferences.settings.calibratedBox != nil {
                        Button("Use automatic") { preferences.settings.calibratedBox = nil }
                    }
                    Text(calibrationText).foregroundStyle(.secondary).font(.caption)
                }
            }
        }
    }

    // MARK: - Step 4: Live Practice Sandbox

    private var practiceStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            let hasIssue = state.error != nil || !trusted
            HStack(spacing: 12) {
                Circle()
                    .fill(state.isRunning ? (hasIssue ? Color.orange : Color.green) : Color.secondary.opacity(0.4))
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(practiceStatusHeadline)
                        .font(.headline)
                    Text("Toggle tracking anytime with \(preferences.settings.toggleHotKey.display) or touch your mouse to pause hand control automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !state.isRunning {
                    Button("Start Tracking", action: startTracking)
                        .disabled(cameraStatus != .authorized)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let error = state.error {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Permissions") { currentStep = .permissions }.font(.caption)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if !trusted {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Grant Accessibility access so hand movements can move the cursor and click practice targets.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Permissions") { currentStep = .permissions }.font(.caption)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 12) {
                practiceRow(
                    done: practiceTookControl,
                    title: preferences.settings.requireReadyPose
                        ? "1. Hold an open hand still for half a second to take control"
                        : "1. Raise your hand to move the pointer"
                )

                VStack(alignment: .leading, spacing: 8) {
                    practiceRow(
                        done: hitTargets.count == 3,
                        title: preferences.settings.dwellClick
                            ? "2. Hold the cursor still (or pinch) on all three practice targets"
                            : "2. Aim at each target and pinch thumb + index to click"
                    )
                    HStack(spacing: 12) {
                        ForEach(1...3, id: \.self) { index in
                            let hit = hitTargets.contains(index)
                            Button {
                                handleTargetTap(index)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: hit ? "checkmark.circle.fill" : "target")
                                    Text(hit ? "Hit \(index)" : "Target \(index)")
                                }
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(hit ? .white : .primary)
                                .background(hit ? Color.green : Color.accentColor.opacity(0.14),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if let targetHint {
                        Text(targetHint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    practiceRow(
                        done: practicedScroll,
                        title: preferences.settings.dwellClick
                            ? "3. Try scrolling: dwell or click Try Scroll Mode below, then move your hand up or down (rest 2 s to exit)"
                            : "3. Try scrolling: make a fist or raise two fingers, then move slightly up or down"
                    )
                    HStack(spacing: 10) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(1...10, id: \.self) { row in
                                    Text("Practice line \(row): scroll down to reach the bottom")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Text("Reached the bottom!")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                    .background(
                                        GeometryReader { geo in
                                            Color.clear.onChange(of: geo.frame(in: .named("practiceScroll")).minY) { _, newY in
                                                if initialScrollBottomY == nil {
                                                    initialScrollBottomY = newY
                                                } else if state.isRunning, let start = initialScrollBottomY,
                                                          start > 72, newY <= 68 {
                                                    practicedScroll = true
                                                }
                                            }
                                            .onAppear {
                                                initialScrollBottomY = geo.frame(in: .named("practiceScroll")).minY
                                            }
                                        }
                                    )
                            }
                            .padding(8)
                        }
                        .coordinateSpace(name: "practiceScroll")
                        .frame(height: 68)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))

                        VStack(spacing: 6) {
                            if state.isRunning {
                                Button(state.mode == .scrollMode ? "Exit Scroll" : "Try Scroll Mode", action: toggleScrollMode)
                                    .font(.caption)
                            }
                            if !practicedScroll {
                                Button("Skip", action: { practicedScroll = true })
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Quick gesture reference").font(.subheadline.weight(.semibold))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .top), count: 3), spacing: 10) {
                    ForEach(Self.signs, id: \.caption) { sign in
                        VStack(spacing: 4) {
                            HandSignView(pose: sign.pose, arrow: sign.arrow, hand: preferences.settings.mainHand, label: sign.caption)
                                .frame(width: 60, height: 60)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                            Text(sign.caption).font(.caption2).multilineTextAlignment(.center)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var practiceStatusHeadline: String {
        if !state.isRunning { return "Start tracking to practice right here" }
        if state.error != nil || !trusted { return "Tracking needs setup before cursor input works" }
        return "Tracking live: \(state.gestureLabel)"
    }

    private func handleTargetTap(_ index: Int) {
        let recentHandClick = state.isRunning && (CACurrentMediaTime() - lastHandClickAt <= 0.6)
        guard recentHandClick else {
            targetHint = state.isRunning
                ? "That click came from a mouse or keyboard. Try clicking Target \(index) with your hand or dwell click."
                : "Start Tracking above first, then click Target \(index) with your hand or dwell click."
            return
        }
        targetHint = nil
        hitTargets.insert(index)
        practiceTookControl = true
    }

    private func stepComplete(_ step: Step) -> Bool {
        switch step {
        case .profile: return currentStep.rawValue > Step.profile.rawValue
        case .permissions: return cameraStatus == .authorized && trusted
        case .displays: return preferences.settings.cameraPlacement != nil || currentStep.rawValue > Step.displays.rawValue
        case .practice: return hitTargets.count == 3
        }
    }

    private func permissionCard<Content: View>(title: String, detail: String, granted: Bool,
                                               @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.title2)
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(.headline)
                    if granted {
                        Text("Allowed").font(.caption.weight(.medium)).foregroundStyle(.green)
                    }
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                content()
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
    }

    private func practiceRow(done: Bool, title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? .green : .secondary)
            Text(title).font(.subheadline)
        }
    }

    private var displaySummary: String {
        let names = ListFormatter.localizedString(byJoining: displays.map(\.name))
        return displays.count == 1 ? "Conductor sees 1 display: \(names)." : "Conductor sees \(displays.count) displays: \(names)."
    }

    private var lookText: String {
        guard let model = preferences.settings.lookModel, let pass = model.passes.first else { return "" }
        let distances = model.passes.count == 1 ? "1 distance" : "\(model.passes.count) distances"
        return "Calibrated at \(distances) for \(pass.targets.count) displays."
    }

    private var isCalibrating: Bool {
        if case .running = state.calibration { return true }
        return false
    }

    private var calibrationText: String {
        switch state.calibration {
        case .none: return preferences.settings.calibratedBox == nil ? "" : "Calibrated."
        case .running(let seconds): return "Trace your reach… \(seconds)s"
        case .finished: return "Calibrated."
        case .failed: return "Didn't get a usable area. Try tracing a wider reach."
        }
    }

    private static let signs: [(pose: HandPose, arrow: HandSignView.Arrow?, caption: String)] = [
        (HandPoseExamples.openHand(), nil, "Open hand: take control"),
        (HandPoseExamples.pinched(.indexTip), nil, "Index pinch: click / drag"),
        (HandPoseExamples.pinched(.middleTip), nil, "Middle pinch: right click"),
        (HandPoseExamples.fist(), .upDown, "Fist up/down: scroll"),
        (HandPoseExamples.twoFingers(), .leftRight, "Two-finger flick: back/fwd"),
        (HandPoseExamples.pointingSign(.up), nil, "Point + thumb out: switch screen"),
    ]

    private func open(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
