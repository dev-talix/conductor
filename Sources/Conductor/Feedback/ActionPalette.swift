import AppKit
import Combine
import SwiftUI

/// Non-activating floating assistive action bar. Clicking or dwelling on any button never steals
/// keyboard focus from the user's frontmost app, enabling one-tap/one-dwell access to double-click,
/// right-click, sticky drag, scroll mode, Dictation, on-screen keyboard, Undo, and hands-free pause.
@MainActor
final class ActionPalette {
    @MainActor
    final class PaletteState: ObservableObject {
        /// True ONLY when this bar explicitly paused an active dwell-click session (with no hot
        /// corner or pause gesture configured), arming `.activeAlways` hover-resume on the Resume button.
        @Published var pausedDwellByBar = false
    }

    private let panel: NonActivatingPanel
    private let state: TrackingState
    private let preferences: Preferences
    private let paletteState = PaletteState()
    private weak var engine: Engine?
    private var cancellables: Set<AnyCancellable> = []
    private var temporaryVisible = false
    private var hostingView: AlwaysTrackingHostingView<ActionPaletteView>?
    private var hoverResumeTask: Task<Void, Never>?

    init(state: TrackingState, preferences: Preferences, engine: Engine) {
        self.state = state
        self.preferences = preferences
        self.engine = engine

        let panel = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 58),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        self.panel = panel

        preferences.$settings
            .map(\.showActionBar)
            .removeDuplicates()
            .combineLatest(state.$isRunning)
            .sink { [weak self] pinned, running in
                self?.syncVisibility(pinned: pinned, running: running)
            }
            .store(in: &cancellables)

        preferences.$settings
            .map(\.dwellClick)
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self, enabled else { return }
                self.cancelHoverResume()
                self.paletteState.pausedDwellByBar = false
            }
            .store(in: &cancellables)
    }

    /// Toggles the floating bar beside the live cursor (triggered by `.actionMenu` gesture or dwell).
    /// When the bar is already pinned (`showActionBar == true`), repositions it near the cursor
    /// without marking `temporaryVisible` so unpinning later hides it cleanly.
    func toggleAtCursor() {
        if preferences.settings.showActionBar {
            if panel.isVisible {
                positionPanel(near: NSEvent.mouseLocation)
            } else if state.isRunning {
                show(near: NSEvent.mouseLocation)
            }
            return
        }
        if panel.isVisible {
            temporaryVisible = false
            hide()
            return
        }
        temporaryVisible = true
        show(near: NSEvent.mouseLocation)
    }

    func hide() {
        cancelHoverResume()
        temporaryVisible = false
        panel.orderOut(nil)
        panel.contentView = nil
        hostingView = nil
    }

    private func syncVisibility(pinned: Bool, running: Bool) {
        if !running {
            paletteState.pausedDwellByBar = false
        }
        guard running, pinned || temporaryVisible else {
            hide()
            return
        }
        if !panel.isVisible {
            show(near: nil)
        }
    }

    private func show(near cursor: NSPoint?) {
        if hostingView == nil {
            let view = ActionPaletteView(
                state: state,
                preferences: preferences,
                paletteState: paletteState,
                armAction: { [weak self] action in
                    guard let self else { return }
                    // Transient Action Bar arming stays separate from persisted Settings.dwellAction
                    // so clicking 2x/Right/Drag never races a debounced refresh or alters defaults.
                    if action == .leftClick, self.preferences.settings.dwellAction != .leftClick {
                        self.preferences.settings.dwellAction = .leftClick
                    }
                    self.engine?.armClickAction(action)
                    if !self.preferences.settings.showActionBar {
                        self.hide()
                    }
                },
                dropDrag: { [weak self] in self?.engine?.dropDragLock() },
                toggleScroll: { [weak self] in self?.engine?.toggleScrollMode() },
                dictate: { [weak self] in self?.engine?.performSystemAction(.dictation) },
                keyboard: { [weak self] in self?.engine?.performSystemAction(.accessibilityKeyboard) },
                undo: { [weak self] in
                    self?.engine?.performShortcut(Shortcut(keyCode: 6, modifiers: CGEventFlags.maskCommand.rawValue))
                },
                togglePause: { [weak self] in self?.handlePauseButton() }
            )
            let host = AlwaysTrackingHostingView(rootView: view)
            host.onPointerMoved = { [weak self] localPoint, bounds in
                self?.handlePanelHover(localPoint: localPoint, bounds: bounds)
            }
            host.onPointerExited = { [weak self] in
                self?.cancelHoverResume()
            }
            let fitted = host.fittingSize
            let size = NSSize(width: max(fitted.width, 480), height: max(fitted.height, 56))
            host.frame = NSRect(origin: .zero, size: size)
            hostingView = host
            panel.contentView = host
            panel.setContentSize(size)
        }
        positionPanel(near: cursor)
        panel.orderFrontRegardless()
    }

    private func handlePauseButton() {
        let settings = preferences.settings
        let hasHandsFreeResume = settings.hotCornerPause != .none
            || Trigger.allCases.contains { settings.gestureMap[$0] == .pauseTracking }
        if hasHandsFreeResume {
            paletteState.pausedDwellByBar = false
            engine?.toggleHandsFreePause()
            return
        }
        if settings.dwellClick {
            // Explicitly paused dwell from the bar: arm hover-resume on the Resume button so a
            // dwell-only user can always re-enable clicks without touching the keyboard.
            paletteState.pausedDwellByBar = true
            preferences.settings.dwellClick = false
        } else if paletteState.pausedDwellByBar {
            cancelHoverResume()
            paletteState.pausedDwellByBar = false
            preferences.settings.dwellClick = true
        } else {
            // Dwell is already off and no hands-free pause gesture/hot corner is configured:
            // stop tracking cleanly (matching Menu Bar > Pause Tracking) instead of turning Dwell on.
            engine?.stop()
        }
    }

    /// Uses AppKit's `.activeAlways` tracking area so hover-resume works reliably inside a
    /// non-activating panel even when another app is frontmost, and ONLY when this bar paused dwell.
    private func handlePanelHover(localPoint: NSPoint, bounds: NSRect) {
        guard paletteState.pausedDwellByBar, !preferences.settings.dwellClick else {
            cancelHoverResume()
            return
        }
        // The Pause/Resume button sits at the trailing edge of the bar.
        let resumeZone = NSRect(x: max(0, bounds.maxX - 88), y: 0, width: 88, height: bounds.height)
        guard resumeZone.contains(localPoint) else {
            cancelHoverResume()
            return
        }
        guard hoverResumeTask == nil else { return }
        let delay = max(0.4, preferences.settings.dwellTime)
        hoverResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.paletteState.pausedDwellByBar else { return }
            self.hoverResumeTask = nil
            self.paletteState.pausedDwellByBar = false
            self.preferences.settings.dwellClick = true
        }
    }

    private func cancelHoverResume() {
        hoverResumeTask?.cancel()
        hoverResumeTask = nil
    }

    private func positionPanel(near cursor: NSPoint?) {
        let screen = (cursor.flatMap { pt in NSScreen.screens.first { $0.frame.contains(pt) } })
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let origin: NSPoint
        if let cursor {
            let x = (cursor.x - size.width / 2).clamped(to: visible.minX + 12 ... max(visible.minX + 12, visible.maxX - size.width - 12))
            let above = cursor.y + 32
            let y = above + size.height <= visible.maxY - 12 ? above : max(visible.minY + 12, cursor.y - size.height - 32)
            origin = NSPoint(x: x, y: y)
        } else {
            origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 20)
        }
        panel.setFrameOrigin(origin)
    }
}

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// NSHostingView subclass with an `.activeAlways` tracking area so hover detection works inside
/// a non-activating panel even when another app is active in front.
private final class AlwaysTrackingHostingView<Content: View>: NSHostingView<Content> {
    var onPointerMoved: ((NSPoint, NSRect) -> Void)?
    var onPointerExited: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerMoved?(convert(event.locationInWindow, from: nil), bounds)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerMoved?(convert(event.locationInWindow, from: nil), bounds)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerExited?()
    }
}

private struct ActionPaletteView: View {
    @ObservedObject var state: TrackingState
    @ObservedObject var preferences: Preferences
    @ObservedObject var paletteState: ActionPalette.PaletteState
    let armAction: (Settings.DwellAction) -> Void
    let dropDrag: () -> Void
    let toggleScroll: () -> Void
    let dictate: () -> Void
    let keyboard: () -> Void
    let undo: () -> Void
    let togglePause: () -> Void

    private var activeDwellAction: Settings.DwellAction {
        state.feedback.dwellAction
    }

    private var hasHandsFreeResume: Bool {
        preferences.settings.hotCornerPause != .none
            || Trigger.allCases.contains { preferences.settings.gestureMap[$0] == .pauseTracking }
    }

    var body: some View {
        HStack(spacing: 6) {
            PaletteButton(
                symbol: "cursorarrow.click",
                label: "Click",
                active: activeDwellAction == .leftClick && !state.feedback.dragLocked,
                action: { armAction(.leftClick) }
            )
            PaletteButton(
                symbol: "cursorarrow.click.2",
                label: "2×",
                active: activeDwellAction == .doubleClick,
                action: { armAction(.doubleClick) }
            )
            PaletteButton(
                symbol: "contextualmenu.and.cursorarrow",
                label: "Right",
                active: activeDwellAction == .rightClick,
                action: { armAction(.rightClick) }
            )
            PaletteButton(
                symbol: state.feedback.dragLocked ? "lock.fill" : "hand.pinch",
                label: state.feedback.dragLocked ? "Drop" : "Drag",
                active: state.feedback.dragLocked || activeDwellAction == .dragLock,
                tint: state.feedback.dragLocked ? .orange : .accentColor,
                action: {
                    if state.feedback.dragLocked { dropDrag() } else { armAction(.dragLock) }
                }
            )
            Divider().frame(height: 30)
            PaletteButton(
                symbol: "arrow.up.arrow.down",
                label: "Scroll",
                active: state.mode == .scrollMode,
                tint: .purple,
                action: toggleScroll
            )
            PaletteButton(
                symbol: "mic",
                label: "Dictate",
                active: false,
                action: dictate
            )
            PaletteButton(
                symbol: "keyboard",
                label: "Keys",
                active: false,
                action: keyboard
            )
            PaletteButton(
                symbol: "arrow.uturn.backward",
                label: "Undo",
                active: false,
                action: undo
            )
            Divider().frame(height: 30)
            pauseOrResumeButton
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var pauseOrResumeButton: some View {
        let isDwellPaused = paletteState.pausedDwellByBar && !preferences.settings.dwellClick
        let isPausedState = isDwellPaused || state.mode == .paused
        let label: String = {
            if isDwellPaused { return "Resume clicks" }
            if !hasHandsFreeResume && preferences.settings.dwellClick { return "Pause clicks" }
            return state.mode == .paused ? "Resume" : "Pause"
        }()
        let symbol = isPausedState ? "play.fill" : "pause.fill"
        PaletteButton(
            symbol: symbol,
            label: label,
            active: isPausedState,
            tint: isPausedState ? .green : .secondary,
            action: togglePause
        )
    }
}

private struct PaletteButton: View {
    let symbol: String
    let label: String
    let active: Bool
    var tint: Color = .accentColor
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .frame(minWidth: 46, minHeight: 40)
            .padding(.horizontal, 4)
            .foregroundStyle(active ? .white : .primary)
            .background(active ? tint : Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
