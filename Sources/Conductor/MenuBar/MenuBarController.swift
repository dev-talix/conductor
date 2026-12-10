import AppKit
import SwiftUI
import Combine

/// Owns the status item. Everything the user can do starts here.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate, NSWindowDelegate {
    private let statusItem: NSStatusItem
    private let state = TrackingState()
    private let preferences = Preferences()
    private let engine: Engine
    private var previewWindow: NSWindow?
    private var settingsWindow: SettingsWindowController?
    private var setupWindow: NSWindow?
    private var hotKey: HotKey?
    private var activeHotKeyShortcut = HotKey.defaultShortcut
    private var hotKeyErrorMessage: String?
    private var nextHotKeyID: UInt32 = 1
    private var cursorRing: CursorRing?
    private var handMap: HandMap?
    private var actionPalette: ActionPalette?
    private var cues: Cues?
    private var physicalInputMonitor: PhysicalInputMonitor?
    private let lookCalibration = LookCalibrationController()
    private let gestureCheck = GestureCheckController()
    private let updates = UpdateController()
    private var cancellables: Set<AnyCancellable> = []

    private let toggleItem = NSMenuItem(title: "Start Tracking", action: #selector(toggleTracking), keyEquivalent: "t")
    private let hotKeyItem = NSMenuItem(title: "Hotkey: ⌃⌥⌘H", action: nil, keyEquivalent: "")
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let handMapItem = NSMenuItem(title: "Show Hand Map", action: #selector(toggleHandMap), keyEquivalent: "")
    private let actionBarItem = NSMenuItem(title: "Show Action Bar", action: #selector(toggleActionBar), keyEquivalent: "")

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        engine = Engine(state: state, preferences: preferences)
        super.init()
        statusItem.button?.image = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: "Conductor")
        statusItem.menu = buildMenu()
        statusItem.menu?.delegate = self

        let ring = CursorRing(state: state, preferences: preferences)
        cursorRing = ring
        engine.setOnCursorMoved { [weak ring] point in
            guard let ring, ring.isShowing else { return }
            DispatchQueue.main.async { [weak ring] in
                ring?.followGlide(cgPoint: point)
            }
        }
        handMap = HandMap(state: state, preferences: preferences)
        actionPalette = ActionPalette(state: state, preferences: preferences, engine: engine)
        cues = Cues(state: state, preferences: preferences)
        state.events
            .sink { [weak self] event in
                guard let self else { return }
                switch event {
                case .toggleActionMenu:
                    self.actionPalette?.toggleAtCursor()
                case .dwellActionReset(let consumed):
                    if self.preferences.settings.dwellAction == consumed {
                        self.preferences.settings.dwellAction = .leftClick
                    }
                default:
                    break
                }
            }
            .store(in: &cancellables)
        let monitor = PhysicalInputMonitor { [weak self] kind in
            self?.engine.notePhysicalInput(kind)
        }
        physicalInputMonitor = monitor
        registerHotKey(preferences.settings.toggleHotKey)

        // Push preference edits to the camera queue, debounced so slider drags don't flood it.
        preferences.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.engine.refreshFromMainActor() }
            .store(in: &cancellables)
        preferences.$settings
            .map(\.toggleHotKey)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] shortcut in self?.registerHotKey(shortcut) }
            .store(in: &cancellables)
        preferences.$settings
            .map(\.showHandMap)
            .removeDuplicates()
            .sink { [weak self] visible in self?.engine.setVisualSurfaces(handMap: visible) }
            .store(in: &cancellables)

        // Screen size can change (display plugged in, resolution switch) while we run.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.engine.refreshFromMainActor() }
            .store(in: &cancellables)
        state.$isRunning
            .sink { [weak self] running in
                self?.updateIcon(running: running)
                if running {
                    self?.physicalInputMonitor?.start()
                } else {
                    self?.physicalInputMonitor?.stop()
                }
            }
            .store(in: &cancellables)

        installSystemPowerObservers()

        // Logs left from the last run (quit while recording, a failed upload) go now.
        engine.uploadLogs()

        // Per-app profiles follow the frontmost app through the lightweight fast path.
        let initialFront = NSWorkspace.shared.frontmostApplication
        engine.updateFrontmostApp(initialFront?.bundleIdentifier, pid: initialFront?.processIdentifier)
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                guard let self, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                self.engine.updateFrontmostApp(app.bundleIdentifier, pid: app.processIdentifier)
            }
            .store(in: &cancellables)

        let setupComplete = UserDefaults.standard.bool(forKey: "setupComplete")
        if !setupComplete {
            DispatchQueue.main.async { [weak self] in self?.showSetup() }
        } else if preferences.settings.startTrackingOnLaunch {
            Task { @MainActor [weak self] in
                await self?.engine.start(userInitiated: false)
            }
        }
        updates.start()
    }

    private func registerHotKey(_ shortcut: Shortcut) {
        if hotKey != nil, activeHotKeyShortcut == shortcut {
            hotKeyErrorMessage = nil
            hotKeyItem.title = "Hotkey: \(shortcut.display)"
            return
        }
        guard HotKey.isValidGlobalShortcut(shortcut) else {
            hotKeyErrorMessage = "Global shortcuts need ⌘, ⌃, ⌥, or a function key (F1–F12)."
            return
        }
        // Keep the currently working hotkey until the replacement succeeds, releasing the old
        // registration first only if registering the exact same shortcut.
        let id = nextHotKeyID
        nextHotKeyID &+= 1
        let candidate = HotKey(shortcut: shortcut, id: id) { [weak self] in
            Task { @MainActor in self?.toggleTracking() }
        }
        if candidate.isRegistered {
            hotKey = candidate
            activeHotKeyShortcut = shortcut
            hotKeyErrorMessage = nil
            hotKeyItem.title = "Hotkey: \(shortcut.display)"
        } else {
            hotKeyErrorMessage = candidate.registrationError
            if hotKey == nil {
                hotKeyItem.title = "Hotkey \(shortcut.display) unavailable"
            } else {
                hotKeyItem.title = "Hotkey: \(activeHotKeyShortcut.display)"
            }
            if let error = candidate.registrationError {
                NSLog("Conductor: \(error)")
            }
        }
    }

    private func installSystemPowerObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.engine.suspendForSystemEvent(reason: "sleep") }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.engine.resumeFromSystemEvent(reason: "sleep") }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.screensDidSleepNotification)
            .sink { [weak self] _ in self?.engine.suspendForSystemEvent(reason: "displaySleep") }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.screensDidWakeNotification)
            .sink { [weak self] _ in self?.engine.resumeFromSystemEvent(reason: "displaySleep") }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification)
            .sink { [weak self] _ in self?.engine.suspendForSystemEvent(reason: "sessionSwitch") }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification)
            .sink { [weak self] _ in self?.engine.resumeFromSystemEvent(reason: "sessionSwitch") }
            .store(in: &cancellables)
        // Control+Command+Q screen lock posts distributed lock notifications even while the display
        // stays awake, unlike NSWorkspace.sessionDidResignActiveNotification (fast user switching).
        let distributed = DistributedNotificationCenter.default()
        distributed.publisher(for: NSNotification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.engine.suspendForSystemEvent(reason: "screenLock") }
            .store(in: &cancellables)
        distributed.publisher(for: NSNotification.Name("com.apple.screenIsUnlocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.engine.resumeFromSystemEvent(reason: "screenLock") }
            .store(in: &cancellables)
    }

    @objc func showSetup() {
        if setupWindow == nil {
            let view = SetupAssistantView(
                preferences: preferences, state: state,
                uploads: engine.logUploader != nil,
                calibrate: { [weak self] in self?.calibrate() },
                calibrateLook: { [weak self] in self?.calibrateLook() },
                startTracking: { [weak self] in
                    guard let self, !self.state.isRunning else { return }
                    Task { await self.engine.start() }
                },
                toggleScrollMode: { [weak self] in self?.engine.toggleScrollMode() },
                done: { [weak self] in
                    UserDefaults.standard.set(true, forKey: "setupComplete")
                    self?.setupWindow?.close()
                })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Conductor Setup"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            setupWindow = window
        }
        present(setupWindow)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === previewWindow {
            // Destroy PreviewView and its AVCaptureVideoPreviewLayer on close so neither
            // TrackingState updates nor video preview compositing run in the background.
            engine.setVisualSurfaces(preview: false)
            previewWindow?.delegate = nil
            previewWindow?.contentViewController = nil
            previewWindow = nil
        } else if closed === setupWindow {
            // Release SetupAssistantView so its permission-polling timer stops when closed.
            setupWindow?.delegate = nil
            setupWindow?.contentViewController = nil
            setupWindow = nil
        }
    }

    /// Opens the preview so you can see yourself, then records your reach. When invoked from the
    /// Setup Assistant, closes the temporary preview afterward and restores focus to setup so the
    /// wizard's Continue button and Practice step stay unobstructed.
    @objc func calibrate() {
        let hadPreviewOpen = previewWindow?.isVisible == true
        let returnToSetup = setupWindow?.isVisible == true
        showPreview()
        let preferences = self.preferences
        let engine = self.engine
        Task { [weak self] in
            await engine.calibrate { box in
                if let box { preferences.settings.calibratedBox = box }
                guard let self, returnToSetup else { return }
                if !hadPreviewOpen { self.previewWindow?.close() }
                self.present(self.setupWindow)
            }
        }
    }

    /// Walks a dot around every display and saves the head angles seen for each as one pass at the
    /// current sitting distance, then switches to the "Display you're looking at" mode so the
    /// result is used right away. After the first pass, a hint says to repeat it from other seats.
    @objc func calibrateLook() {
        let displays = DisplayLayout.current()
        let preferences = self.preferences
        lookCalibration.start(displays: displays, engine: engine) { [weak self] result in
            switch result {
            case .success(let pass)?:
                let model = (preferences.settings.lookModel ?? LookModel(passes: [])).adding(pass)
                preferences.settings.lookModel = model
                preferences.settings.displayMode = .lookedAt
                let alert = NSAlert()
                let switchHint = Self.switchHint(preferences.settings.gestureMap)
                switch LookCalibration.quality(of: pass) {
                case .clear:
                    alert.messageText = "Saved for this distance"
                    alert.informativeText = "Your head tells the screens apart clearly from here."
                case .weak:
                    alert.messageText = "Saved, but it's a close call from here"
                    alert.informativeText = "Your head moves only a little between screens from this distance, so near the edge between them Conductor may pick the wrong one. \(switchHint)"
                }
                // The setup assistant's own text already says to repeat it from other seats.
                if model.passes.count == 1, self?.setupWindow?.isVisible != true {
                    alert.informativeText += "\n\nIf you also work sitting further back, run Calibrate Look again from there. Conductor keeps one pass per distance."
                }
                alert.runModal()
            case .failure(let failure)?:
                let alert = NSAlert()
                alert.messageText = "Look calibration didn't work"
                alert.informativeText = Self.message(for: failure, displays: displays)
                if case .indistinct = failure { alert.informativeText += " \(Self.switchHint(preferences.settings.gestureMap))" }
                alert.runModal()
            case nil:
                break
            }
        }
    }

    /// Opens the preview so you can see yourself, then walks every gesture for each hand and
    /// reports how cleanly the current thresholds read them. The report is saved beside the
    /// gesture logs; nothing is changed by it.
    @objc func checkGestures() {
        showPreview()
        gestureCheck.start(
            engine: engine,
            config: GestureRecognizer.Config(preferences.settings),
            onApply: { [weak self] report in
                guard let self else { return 0 }
                return GestureCheck.apply(report, to: &self.preferences.settings)
            }
        ) { report in
            guard let report else { return }
            do {
                _ = try GestureCheck.save(report)
                self.engine.uploadLogs()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't save the gesture check"
                alert.informativeText = "\(error)"
                alert.runModal()
            }
        }
    }

    /// How to switch screens by hand with the user's current bindings.
    private static func switchHint(_ map: GestureMap) -> String {
        guard let trigger = Trigger.allCases.first(where: { map[$0] == .switchDisplay }) else {
            return "To switch by hand, bind Switch display to a gesture in Settings > Gestures."
        }
        return "\(trigger.title) switches screens by hand."
    }

    private static func message(for failure: LookCalibration.Failure, displays: [DisplayInfo]) -> String {
        func name(_ uuid: String) -> String { displays.first { $0.uuid == uuid }?.name ?? "a display" }
        switch failure {
        case .tooFewSamples(let uuid):
            return "Couldn't see your face while the dot was on \(name(uuid)). Make sure the camera can see you and try again."
        case .indistinct(let a, let b):
            return "Your head barely moved between \(name(a)) and \(name(b)), so Conductor can't tell them apart. Sit a little closer or move your head more, then try again."
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        toggleItem.target = self
        menu.addItem(toggleItem)
        hotKeyItem.isEnabled = false
        menu.addItem(hotKeyItem)
        menu.addItem(.separator())
        // What you look at, then what you set up once, then the app itself.
        let preview = NSMenuItem(title: "Show Preview", action: #selector(showPreview), keyEquivalent: "p")
        preview.target = self
        menu.addItem(preview)
        handMapItem.target = self
        menu.addItem(handMapItem)
        actionBarItem.target = self
        menu.addItem(actionBarItem)
        menu.addItem(.separator())
        for (title, action) in [("Setup Assistant…", #selector(showSetup)), ("Calibrate Reach…", #selector(calibrate)),
                                ("Calibrate Look…", #selector(calibrateLook)), ("Check Gestures…", #selector(checkGestures))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let update = NSMenuItem(title: "Check for Updates…", action: #selector(UpdateController.checkForUpdates(_:)), keyEquivalent: "")
        update.target = updates
        menu.addItem(update)
        let quit = NSMenuItem(title: "Quit Conductor", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        toggleItem.title = state.isRunning ? "Pause Tracking" : "Start Tracking"
        handMapItem.state = preferences.settings.showHandMap ? .on : .off
        actionBarItem.state = preferences.settings.showActionBar ? .on : .off
        if !state.isRunning {
            statusLine.title = AppLocation.warning() ?? "Tracking is off"
        } else if let problem = state.error ?? state.warning {
            statusLine.title = problem
        } else {
            statusLine.title = state.gestureLabel
        }
    }

    private func updateIcon(running: Bool) {
        statusItem.button?.image = NSImage(
            systemSymbolName: running ? "hand.raised.fill" : "hand.raised",
            accessibilityDescription: "Conductor")
    }

    @objc private func toggleTracking() {
        if state.isRunning {
            engine.stop()
        } else {
            Task { await engine.start() }
        }
    }

    @objc private func toggleHandMap() {
        preferences.settings.showHandMap.toggle()
    }

    @objc private func toggleActionBar() {
        preferences.settings.showActionBar.toggle()
    }

    private func showGestureLogs() {
        try? FileManager.default.createDirectory(at: GestureLog.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(GestureLog.directory)
    }

    @objc private func showPreview() {
        if previewWindow == nil {
            let view = PreviewView(state: state, preferences: preferences, session: engine.camera.session)
            let window = makeWindow(title: "Conductor Preview", content: view, size: NSSize(width: 900, height: 480))
            // The preview is for watching yourself while you work in something else, so it stays
            // above other windows, on every space, and doesn't drop behind when the menu is used.
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.delegate = self
            previewWindow = window
        }
        engine.setVisualSurfaces(preview: true)
        present(previewWindow)
        if !state.isRunning { Task { await engine.start() } }
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                preferences: preferences,
                hotKeyError: { [weak self] in self?.hotKeyErrorMessage },
                calibrate: { [weak self] in self?.calibrate() },
                calibrateLook: { [weak self] in self?.calibrateLook() },
                data: DataSettingsView(preferences: preferences,
                                       installID: engine.logUploader?.installID ?? LogUploader.installID(in: .standard),
                                       uploads: engine.logUploader != nil,
                                       showLogs: { [weak self] in self?.showGestureLogs() },
                                       uploadNow: { [weak self] in self?.engine.uploadLogs(force: true) }))
        }
        present(settingsWindow?.window)
    }

    private func makeWindow<V: View>(title: String, content: V, size: NSSize) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quit() {
        NSApp.terminate(nil) // applicationWillTerminate releases held input
    }

    func shutdown() {
        actionPalette?.hide()
        physicalInputMonitor?.stop()
        engine.setOnCursorMoved(nil)
        engine.shutdown()
    }
}
