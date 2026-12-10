import AppKit
import Combine
import os
import QuartzCore

/// A small ring that follows the cursor and shows what Conductor is about to do with both color and
/// monochrome center glyphs (so states remain readable without relying on color alone):
/// - Pinch closing: cyan arc
/// - Dwell countdown: orange arc + target dot (double dot for 2×, right arrow for right-click)
/// - Sticky drag lock: orange full ring + padlock glyph
/// - Ready pose: green arc + checkmark glyph
/// - Scroll / cruise: purple or green ring + directional chevron (double chevron while cruising)
/// - Clutch / hot-corner pause: slate/amber ring + pause bars (`||`)
/// - Target magnetism: subtle dashed outer halo when steadying over a compact button/control.
@MainActor
final class CursorRing {
    private enum Glyph: Equatable {
        case none
        case arrow(Int, cruising: Bool)
        case padlock
        case pauseBars
        case readyCheck
        case dwell(Settings.DwellAction)
    }

    private let window: NSPanel
    private let snapHalo = CAShapeLayer()
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let flash = CAShapeLayer()
    private let glyphHalo = CAShapeLayer()
    private let glyph = CAShapeLayer()
    private var currentGlyph: Glyph = .none
    private var cancellables: Set<AnyCancellable> = []
    private var visible = false
    private let visibilityFlag = OSAllocatedUnfairLock(initialState: false)

    /// Thread-safe visibility check so the 120 Hz glide queue avoids main-thread dispatches when
    /// the ring is hidden.
    nonisolated var isShowing: Bool {
        visibilityFlag.withLock { $0 }
    }

    private func setShowing(_ showing: Bool) {
        visible = showing
        visibilityFlag.withLock { $0 = showing }
    }

    private static let size: CGFloat = 62
    private static let radius: CGFloat = 20

    init(state: TrackingState, preferences: Preferences) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = NSView(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        view.wantsLayer = true
        let center = CGPoint(x: Self.size / 2, y: Self.size / 2)
        let circle = CGPath(ellipseIn: CGRect(x: center.x - Self.radius, y: center.y - Self.radius,
                                              width: Self.radius * 2, height: Self.radius * 2), transform: nil)
        let outerRadius = Self.radius + 5
        let haloCircle = CGPath(ellipseIn: CGRect(x: center.x - outerRadius, y: center.y - outerRadius,
                                                  width: outerRadius * 2, height: outerRadius * 2), transform: nil)
        // The progress arc starts at 12 o'clock and runs clockwise.
        let arcPath = CGMutablePath()
        arcPath.addArc(center: center, radius: Self.radius, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)

        snapHalo.path = haloCircle
        snapHalo.fillColor = nil
        snapHalo.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
        snapHalo.lineWidth = 2
        snapHalo.lineDashPattern = [4, 4]
        snapHalo.opacity = 0

        for layer in [track, arc] {
            layer.fillColor = nil
            layer.lineWidth = 3.5
            layer.lineCap = .round
        }
        track.path = circle
        track.strokeColor = NSColor.black.withAlphaComponent(0.28).cgColor
        arc.path = arcPath
        arc.strokeEnd = 0
        flash.path = circle
        flash.fillColor = NSColor.white.withAlphaComponent(0.55).cgColor
        flash.opacity = 0

        glyphHalo.fillColor = nil
        glyphHalo.lineWidth = 4.5
        glyphHalo.lineCap = .round
        glyphHalo.lineJoin = .round
        glyphHalo.strokeColor = NSColor.black.withAlphaComponent(0.55).cgColor

        glyph.fillColor = nil
        glyph.lineWidth = 2.4
        glyph.lineCap = .round
        glyph.lineJoin = .round
        glyph.strokeColor = NSColor.white.cgColor

        view.layer?.addSublayer(snapHalo)
        view.layer?.addSublayer(track)
        view.layer?.addSublayer(flash)
        view.layer?.addSublayer(arc)
        view.layer?.addSublayer(glyphHalo)
        view.layer?.addSublayer(glyph)
        window.contentView = view

        state.$feedback
            .combineLatest(state.$mode, state.$isRunning, preferences.$settings.map(\.showCursorRing).removeDuplicates())
            .sink { [weak self] feedback, mode, running, enabled in
                self?.update(feedback: feedback, mode: mode, visible: running && enabled)
            }
            .store(in: &cancellables)
        state.clicks
            .sink { [weak self] in self?.flashClick() }
            .store(in: &cancellables)
    }

    private func update(feedback: GestureRecognizer.Feedback, mode: GestureRecognizer.Mode, visible: Bool) {
        let scrolling = mode == .scrollMode || mode == .scroll || feedback.cruising
        let snapped = feedback.snappedTarget != nil
        let (progress, color, nextGlyph): (CGFloat, NSColor, Glyph) = {
            if feedback.hotCorner > 0.02 {
                return (feedback.hotCorner, .systemYellow, .pauseBars)
            }
            if feedback.clutched {
                return (1, .systemGray, .pauseBars)
            }
            if feedback.dragLocked {
                return (1, .systemOrange, .padlock)
            }
            if scrolling {
                let c = feedback.cruiseReady || feedback.cruising ? Self.cruiseColor : Self.scrollColor
                return (1, c, .arrow(feedback.scrollDirection, cruising: feedback.cruising))
            }
            if mode == .waiting {
                return (feedback.ready, .systemGreen, feedback.ready > 0.05 ? .readyCheck : .none)
            }
            if feedback.point > 0.02 {
                return (feedback.point, .systemIndigo, .none)
            }
            if feedback.dwell > 0.02 {
                return (feedback.dwell, .systemOrange, .dwell(feedback.dwellAction))
            }
            return (feedback.pinch, NSColor(calibratedRed: 0.36, green: 0.78, blue: 0.98, alpha: 1), .none)
        }()
        let show = visible && (progress > 0.03 || mode == .drag || scrolling || feedback.dragLocked || feedback.clutched || snapped)
        setShowing(show)
        guard show else {
            if window.isVisible { window.orderOut(nil) }
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        snapHalo.opacity = snapped && !scrolling && !feedback.dragLocked ? 1 : 0
        track.opacity = (progress > 0.03 || mode == .drag || scrolling || feedback.dragLocked || feedback.clutched) ? 1 : 0
        arc.strokeColor = color.cgColor
        arc.strokeEnd = (mode == .drag || feedback.dragLocked || feedback.clutched) ? 1 : progress
        setGlyph(nextGlyph, strokeColor: scrolling ? color : .white)
        CATransaction.commit()
        moveToCursor()
        if !window.isVisible { window.orderFrontRegardless() }
    }

    /// Repositions the ring directly from 120 Hz `CursorGlide` CGEvent coordinates (top-left origin)
    /// while visible, preventing visible ring lag behind a gliding cursor.
    func followGlide(cgPoint: CGPoint) {
        guard visible, window.isVisible else { return }
        guard let origin = Self.appKitOrigin(forCGPoint: cgPoint, size: Self.size,
                                             primaryHeight: NSScreen.screens.first?.frame.height) else {
            moveToCursor()
            return
        }
        window.setFrameOrigin(origin)
    }

    /// Converts a top-left global CGEvent point into the bottom-left AppKit origin for a centered
    /// square overlay window of `size`.
    nonisolated static func appKitOrigin(forCGPoint point: CGPoint, size: CGFloat, primaryHeight: CGFloat?) -> NSPoint? {
        guard let primaryHeight, primaryHeight > 0 else { return nil }
        return NSPoint(x: point.x - size / 2, y: primaryHeight - point.y - size / 2)
    }

    private static let scrollColor = NSColor.systemPurple
    /// The scroll ring once opening the hand would keep the page moving, and while it does.
    private static let cruiseColor = NSColor.systemGreen

    private func setGlyph(_ next: Glyph, strokeColor: NSColor) {
        glyph.strokeColor = strokeColor.cgColor
        guard next != currentGlyph else { return }
        currentGlyph = next
        let c = Self.size / 2
        let path = CGMutablePath()
        switch next {
        case .none:
            break
        case .arrow(0, _):
            path.move(to: CGPoint(x: c - 6, y: c))
            path.addLine(to: CGPoint(x: c + 6, y: c))
        case .arrow(let d, let cruising):
            let tip = CGFloat(-d) * 5
            let offsets: [CGFloat] = cruising ? [-3, 3] : [0]
            for dy in offsets {
                path.move(to: CGPoint(x: c - 6.5, y: c - tip + dy))
                path.addLine(to: CGPoint(x: c, y: c + tip + dy))
                path.addLine(to: CGPoint(x: c + 6.5, y: c - tip + dy))
            }
        case .padlock:
            // Padlock body + shackle so Sticky Drag is unmistakable without color.
            path.addRoundedRect(in: CGRect(x: c - 5.5, y: c - 6.5, width: 11, height: 8), cornerWidth: 1.5, cornerHeight: 1.5)
            path.move(to: CGPoint(x: c - 3.5, y: c + 1.5))
            path.addLine(to: CGPoint(x: c - 3.5, y: c + 4.5))
            path.addArc(center: CGPoint(x: c, y: c + 4.5), radius: 3.5, startAngle: .pi, endAngle: 0, clockwise: true)
            path.addLine(to: CGPoint(x: c + 3.5, y: c + 1.5))
        case .pauseBars:
            path.move(to: CGPoint(x: c - 3.5, y: c - 5.5))
            path.addLine(to: CGPoint(x: c - 3.5, y: c + 5.5))
            path.move(to: CGPoint(x: c + 3.5, y: c - 5.5))
            path.addLine(to: CGPoint(x: c + 3.5, y: c + 5.5))
        case .readyCheck:
            path.move(to: CGPoint(x: c - 5.5, y: c - 0.5))
            path.addLine(to: CGPoint(x: c - 1.5, y: c - 4.5))
            path.addLine(to: CGPoint(x: c + 6, y: c + 4.5))
        case .dwell(.doubleClick):
            path.addEllipse(in: CGRect(x: c - 5.5, y: c - 2, width: 4, height: 4))
            path.addEllipse(in: CGRect(x: c + 1.5, y: c - 2, width: 4, height: 4))
        case .dwell(.rightClick):
            path.move(to: CGPoint(x: c - 3, y: c - 5))
            path.addLine(to: CGPoint(x: c + 4, y: c))
            path.addLine(to: CGPoint(x: c - 3, y: c + 5))
        case .dwell(.dragLock):
            path.addRoundedRect(in: CGRect(x: c - 4.5, y: c - 5.5, width: 9, height: 7), cornerWidth: 1.5, cornerHeight: 1.5)
            path.move(to: CGPoint(x: c - 2.5, y: c + 1.5))
            path.addArc(center: CGPoint(x: c, y: c + 3.5), radius: 2.5, startAngle: .pi, endAngle: 0, clockwise: true)
        case .dwell:
            path.addEllipse(in: CGRect(x: c - 2.5, y: c - 2.5, width: 5, height: 5))
        }
        glyphHalo.path = path
        glyph.path = path
    }

    private func moveToCursor() {
        let mouse = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: mouse.x - Self.size / 2, y: mouse.y - Self.size / 2))
    }

    private func flashClick() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.25
        flash.add(fade, forKey: "flash")
    }
}
