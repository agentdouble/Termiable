import AppKit
import AppUI
import QuartzCore

/// Visual action rendered by Termiable's non-intrusive virtual CTO cursor overlay.
public enum CTOVirtualCursorAction: String, Equatable, Sendable {
    case move
    case click
    case drag
    case scroll
}

/// A cursor movement or pointer-action cue in macOS global display points (origin: top-left of primary screen).
public struct CTOVirtualCursorEvent: Equatable, Sendable {
    public let action: CTOVirtualCursorAction
    public let point: CGPoint
    public let endPoint: CGPoint?
    public let scrollDirection: String?
    /// `false` glides the virtual cursor toward the target without playing the click/scroll pulse yet.
    public let triggerEffect: Bool

    public init(
        action: CTOVirtualCursorAction,
        point: CGPoint,
        endPoint: CGPoint? = nil,
        scrollDirection: String? = nil,
        triggerEffect: Bool = true
    ) {
        self.action = action
        self.point = point
        self.endPoint = endPoint
        self.scrollDirection = scrollDirection
        self.triggerEffect = triggerEffect
    }
}

/// Abstraction for displaying virtual CTO cursor cues (injectable in unit tests without creating AppKit windows).
public protocol CTOVirtualCursorPresenting: Sendable {
    func present(_ event: CTOVirtualCursorEvent)
}

/// No-op presenter useful in unit tests or headless environments.
public struct CTOVirtualCursorNoopPresenter: CTOVirtualCursorPresenting {
    public init() {}
    public func present(_ event: CTOVirtualCursorEvent) {}
}

/// Always-on-top, click-through virtual CTO cursor overlay that shows where Peekaboo acts without ever moving
/// the user's physical mouse cursor or stealing window focus.
public final class CTOVirtualCursorOverlay: CTOVirtualCursorPresenting, @unchecked Sendable {
    public static let shared = CTOVirtualCursorOverlay()

    public static let glideDuration: TimeInterval = 0.26
    public static let dragGlideDuration: TimeInterval = 0.42
    public static let inactivityFadeDelay: TimeInterval = 2.5
    public static let fadeOutDuration: TimeInterval = 0.35

    private let mainActorOverlay = MainActorOverlayBox()

    public init() {}

    /// Converts a macOS global display point (CoreGraphics / Peekaboo origin: top-left of primary display)
    /// into AppKit global screen coordinates (origin: bottom-left of primary display).
    public static func cocoaPoint(fromTopLeft point: CGPoint, primaryScreenHeight: CGFloat) -> NSPoint {
        NSPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    /// Returns the height of the macOS primary display (whose Cocoa frame origin is `(0, 0)`).
    @MainActor
    public static func primaryDisplayHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
    }

    public func present(_ event: CTOVirtualCursorEvent) {
        // Avoid opening real floating windows during XCTest runs unless explicitly rendering views directly.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        DispatchQueue.main.async { [mainActorOverlay] in
            mainActorOverlay.presentOnMain(event)
        }
    }

    public func hide() {
        DispatchQueue.main.async { [mainActorOverlay] in
            mainActorOverlay.hideOnMain()
        }
    }
}

// MARK: - Main-actor AppKit overlay controller

private final class MainActorOverlayBox: @unchecked Sendable {
    private var controller: CTOVirtualCursorPanelController?

    @MainActor
    func presentOnMain(_ event: CTOVirtualCursorEvent) {
        guard NSApp != nil else { return }
        let ctrl = controller ?? {
            let created = CTOVirtualCursorPanelController()
            controller = created
            return created
        }()
        ctrl.present(event)
    }

    @MainActor
    func hideOnMain() {
        controller?.hideImmediately()
    }
}

private final class CTOVirtualCursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class CTOVirtualCursorPanelController {
    private let panel: CTOVirtualCursorPanel
    private let cursorView: CTOVirtualCursorView
    private let trailPanel: CTOVirtualCursorPanel
    private let trailView: CTOVirtualCursorDragTrailView

    private var currentHotspot: NSPoint?
    private var glideTimer: Timer?
    private var fadeTimer: Timer?
    private var trailFadeTimer: Timer?

    init() {
        let size = CTOVirtualCursorView.canvasSize
        panel = CTOVirtualCursorPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        Self.configureOverlayPanel(panel, level: .screenSaver)
        cursorView = CTOVirtualCursorView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = cursorView

        trailPanel = CTOVirtualCursorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Keep the drag trail just beneath the cursor panel so the arrow stays crisp on top.
        Self.configureOverlayPanel(trailPanel, level: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1))
        trailView = CTOVirtualCursorDragTrailView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        trailPanel.contentView = trailView
    }

    deinit {
        glideTimer?.invalidate()
        fadeTimer?.invalidate()
        trailFadeTimer?.invalidate()
    }

    private static func configureOverlayPanel(_ panel: NSPanel, level: NSWindow.Level) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = level
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.animationBehavior = .none
    }

    func present(_ event: CTOVirtualCursorEvent) {
        let primaryHeight = CTOVirtualCursorOverlay.primaryDisplayHeight()
        let startCocoa = CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: event.point, primaryScreenHeight: primaryHeight)

        cancelFadeTimer()
        ensureVisible(at: startCocoa)

        if event.action == .drag, let endTopLeft = event.endPoint, event.triggerEffect {
            let endCocoa = CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: endTopLeft, primaryScreenHeight: primaryHeight)
            showDragTrail(from: startCocoa, to: endCocoa)
            glide(to: startCocoa, duration: CTOVirtualCursorOverlay.glideDuration * 0.75) { [weak self] in
                guard let self else { return }
                self.cursorView.playEffect(action: .click, scrollDirection: nil)
                self.glide(to: endCocoa, duration: CTOVirtualCursorOverlay.dragGlideDuration) { [weak self] in
                    self?.cursorView.playEffect(action: .click, scrollDirection: nil)
                    self?.scheduleInactivityFade()
                }
            }
            return
        }

        glide(to: startCocoa, duration: CTOVirtualCursorOverlay.glideDuration) { [weak self] in
            guard let self else { return }
            if event.triggerEffect {
                self.cursorView.playEffect(action: event.action, scrollDirection: event.scrollDirection)
            }
            self.scheduleInactivityFade()
        }
    }

    func hideImmediately() {
        glideTimer?.invalidate()
        glideTimer = nil
        cancelFadeTimer()
        trailFadeTimer?.invalidate()
        trailFadeTimer = nil
        panel.orderOut(nil)
        trailPanel.orderOut(nil)
        currentHotspot = nil
    }

    private func ensureVisible(at fallbackHotspot: NSPoint) {
        if currentHotspot == nil {
            // Spawn slightly offset from target so even the very first action shows a gentle glide in.
            let initial = NSPoint(x: fallbackHotspot.x - 28, y: fallbackHotspot.y + 20)
            currentHotspot = initial
            placePanel(hotspot: initial)
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        if panel.alphaValue < 0.99 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
    }

    private func placePanel(hotspot: NSPoint) {
        let offset = CTOVirtualCursorView.hotspotPoint
        panel.setFrameOrigin(NSPoint(x: hotspot.x - offset.x, y: hotspot.y - offset.y))
    }

    private func glide(to destination: NSPoint, duration: TimeInterval, completion: @escaping @MainActor () -> Void) {
        glideTimer?.invalidate()
        glideTimer = nil

        let origin = currentHotspot ?? destination
        let dx = destination.x - origin.x
        let dy = destination.y - origin.y
        if hypot(dx, dy) < 1.5 || duration <= 0.01 {
            currentHotspot = destination
            placePanel(hotspot: destination)
            completion()
            return
        }

        let startTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else { timer.invalidate(); return }
                let rawT = min(1.0, max(0.0, (CACurrentMediaTime() - startTime) / duration))
                let eased: Double = rawT < 0.5
                    ? 4 * rawT * rawT * rawT
                    : 1 - pow(-2 * rawT + 2, 3) / 2
                let point = NSPoint(
                    x: origin.x + dx * CGFloat(eased),
                    y: origin.y + dy * CGFloat(eased)
                )
                self.currentHotspot = point
                self.placePanel(hotspot: point)
                if rawT >= 1.0 {
                    timer.invalidate()
                    if self.glideTimer === timer { self.glideTimer = nil }
                    completion()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        glideTimer = timer
    }

    private func showDragTrail(from start: NSPoint, to end: NSPoint) {
        trailFadeTimer?.invalidate()
        let pad: CGFloat = 24
        let minX = min(start.x, end.x) - pad
        let minY = min(start.y, end.y) - pad
        let width = max(48, abs(end.x - start.x) + pad * 2)
        let height = max(48, abs(end.y - start.y) + pad * 2)
        let frame = NSRect(x: minX, y: minY, width: width, height: height)
        trailPanel.setFrame(frame, display: false)
        trailView.frame = NSRect(origin: .zero, size: frame.size)
        trailView.startPoint = NSPoint(x: start.x - minX, y: start.y - minY)
        trailView.endPoint = NSPoint(x: end.x - minX, y: end.y - minY)
        trailView.needsDisplay = true
        trailPanel.alphaValue = 1
        trailPanel.orderFrontRegardless()

        let timer = Timer(timeInterval: 0.9, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.35
                    self.trailPanel.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        if self?.trailPanel.alphaValue == 0 {
                            self?.trailPanel.orderOut(nil)
                        }
                    }
                })
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trailFadeTimer = timer
    }

    private func cancelFadeTimer() {
        fadeTimer?.invalidate()
        fadeTimer = nil
    }

    private func scheduleInactivityFade() {
        cancelFadeTimer()
        let timer = Timer(timeInterval: CTOVirtualCursorOverlay.inactivityFadeDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = CTOVirtualCursorOverlay.fadeOutDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    self.panel.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.panel.alphaValue <= 0.01 {
                            self.panel.orderOut(nil)
                            self.currentHotspot = nil
                        }
                    }
                })
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }
}

// MARK: - Virtual Cursor & Ripple View

/// Draws the CTO virtual pointer (crisp white-outlined arrow + subtle CTO accent pill) and click/scroll animations.
/// Exported as `public` so visual tests can snapshot it deterministically without opening real panels.
public final class CTOVirtualCursorView: NSView {
    public static let canvasSize = NSSize(width: 120, height: 120)
    /// Exact hotspot of the arrow tip inside `canvasSize` (Cocoa bottom-left coordinates).
    public static let hotspotPoint = NSPoint(x: 60, y: 60)

    private var activeAction: CTOVirtualCursorAction = .move
    private var effectProgress: CGFloat = 0 // 0 = idle, (0, 1] = animating effect
    private var scrollDirection: String?
    private var effectTimer: Timer?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        effectTimer?.invalidate()
    }

    public override var isOpaque: Bool { false }

    /// Configures a deterministic static frame for snapshot tests and visual previews.
    public func configurePreview(
        action: CTOVirtualCursorAction,
        effectProgress: CGFloat = 0,
        scrollDirection: String? = nil
    ) {
        effectTimer?.invalidate()
        effectTimer = nil
        self.activeAction = action
        self.effectProgress = max(0, min(1, effectProgress))
        self.scrollDirection = scrollDirection
        needsDisplay = true
    }

    public func playEffect(action: CTOVirtualCursorAction, scrollDirection: String?) {
        guard action == .click || action == .scroll || action == .drag else { return }
        effectTimer?.invalidate()
        activeAction = action
        self.scrollDirection = scrollDirection
        effectProgress = 0.01
        needsDisplay = true

        let duration: TimeInterval = action == .scroll ? 0.48 : 0.42
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else { timer.invalidate(); return }
                let t = min(1.0, max(0.0, (CACurrentMediaTime() - start) / duration))
                if t >= 1.0 {
                    timer.invalidate()
                    if self.effectTimer === timer { self.effectTimer = nil }
                    self.effectProgress = 0
                } else {
                    self.effectProgress = CGFloat(t)
                }
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        effectTimer = timer
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let tip = Self.hotspotPoint
        let accent = WorkspaceTheme.accent

        // 1. Action pulse / ripple centered on the exact pointer tip.
        if effectProgress > 0 {
            switch activeAction {
            case .click, .drag:
                drawClickRipple(in: ctx, at: tip, progress: effectProgress, accent: accent)
            case .scroll:
                drawScrollCue(in: ctx, at: tip, progress: effectProgress, direction: scrollDirection, accent: accent)
            case .move:
                break
            }
        }

        // 2. Crisp CTO virtual pointer arrow (tip anchored at `tip`).
        drawPointerArrow(in: ctx, tip: tip, accent: accent)

        // 3. Compact CTO badge tucked near the arrow tail.
        drawCTOBadge(in: ctx, tip: tip, accent: accent)
    }

    private func drawClickRipple(in ctx: CGContext, at tip: NSPoint, progress: CGFloat, accent: NSColor) {
        let eased = 1 - pow(1 - progress, 3)
        let outerRadius = 5 + 24 * eased
        let outerAlpha = max(0, (1 - progress) * 0.85)

        ctx.saveGState()
        // Outer expanding ring
        let outerRect = CGRect(x: tip.x - outerRadius, y: tip.y - outerRadius, width: outerRadius * 2, height: outerRadius * 2)
        ctx.setStrokeColor(accent.withAlphaComponent(outerAlpha).cgColor)
        ctx.setLineWidth(2.4 - 1.2 * eased)
        ctx.strokeEllipse(in: outerRect)

        // Subtle translucent fill halo
        let fillAlpha = max(0, (1 - progress) * 0.22)
        ctx.setFillColor(accent.withAlphaComponent(fillAlpha).cgColor)
        ctx.fillEllipse(in: outerRect)

        // Secondary crisp inner ring for unmistakable click readability on both light & dark screens
        let innerRadius = 3 + 13 * eased
        let innerRect = CGRect(x: tip.x - innerRadius, y: tip.y - innerRadius, width: innerRadius * 2, height: innerRadius * 2)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(outerAlpha * 0.9).cgColor)
        ctx.setLineWidth(1.2)
        ctx.strokeEllipse(in: innerRect)
        ctx.restoreGState()
    }

    private func drawScrollCue(in ctx: CGContext, at tip: NSPoint, progress: CGFloat, direction: String?, accent: NSColor) {
        let alpha = max(0, sin(Double(progress) * .pi))
        let travel = (progress - 0.5) * 14
        let dir = (direction ?? "down").lowercased()
        let dx: CGFloat = dir == "left" ? -travel : (dir == "right" ? travel : 0)
        let dy: CGFloat = dir == "up" ? travel : (dir == "down" ? -travel : 0)
        let center = CGPoint(x: tip.x + 18 + dx, y: tip.y + 12 + dy)

        ctx.saveGState()
        let pill = CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)
        ctx.setFillColor(accent.withAlphaComponent(CGFloat(alpha) * 0.9).cgColor)
        ctx.fillEllipse(in: pill)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(CGFloat(alpha) * 0.95).cgColor)
        ctx.setLineWidth(1.4)
        ctx.strokeEllipse(in: pill)

        let chevron = CGMutablePath()
        switch dir {
        case "up":
            chevron.move(to: CGPoint(x: center.x - 4, y: center.y - 1.5))
            chevron.addLine(to: CGPoint(x: center.x, y: center.y + 3))
            chevron.addLine(to: CGPoint(x: center.x + 4, y: center.y - 1.5))
        case "left":
            chevron.move(to: CGPoint(x: center.x + 1.5, y: center.y - 4))
            chevron.addLine(to: CGPoint(x: center.x - 3, y: center.y))
            chevron.addLine(to: CGPoint(x: center.x + 1.5, y: center.y + 4))
        case "right":
            chevron.move(to: CGPoint(x: center.x - 1.5, y: center.y - 4))
            chevron.addLine(to: CGPoint(x: center.x + 3, y: center.y))
            chevron.addLine(to: CGPoint(x: center.x - 1.5, y: center.y + 4))
        default: // down
            chevron.move(to: CGPoint(x: center.x - 4, y: center.y + 1.5))
            chevron.addLine(to: CGPoint(x: center.x, y: center.y - 3))
            chevron.addLine(to: CGPoint(x: center.x + 4, y: center.y + 1.5))
        }
        ctx.addPath(chevron)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(CGFloat(alpha)).cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawPointerArrow(in ctx: CGContext, tip: NSPoint, accent: NSColor) {
        let arrow = CGMutablePath()
        // Classic macOS pointer geometry anchored at `tip` (pointing up-left in Cocoa y-up coordinates).
        arrow.move(to: tip)
        arrow.addLine(to: CGPoint(x: tip.x, y: tip.y - 21))
        arrow.addLine(to: CGPoint(x: tip.x + 5.2, y: tip.y - 16.2))
        arrow.addLine(to: CGPoint(x: tip.x + 8.6, y: tip.y - 23.2))
        arrow.addLine(to: CGPoint(x: tip.x + 11.7, y: tip.y - 21.6))
        arrow.addLine(to: CGPoint(x: tip.x + 8.3, y: tip.y - 14.8))
        arrow.addLine(to: CGPoint(x: tip.x + 14.6, y: tip.y - 14.8))
        arrow.closeSubpath()

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 4, color: NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.addPath(arrow)
        ctx.setFillColor(accent.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(arrow)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.75)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawCTOBadge(in ctx: CGContext, tip: NSPoint, accent: NSColor) {
        let badgeRect = CGRect(x: tip.x + 14, y: tip.y - 29, width: 29, height: 14)
        let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 7, cornerHeight: 7, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.30).cgColor)
        ctx.addPath(pillPath)
        ctx.setFillColor(accent.blended(withFraction: 0.25, of: .black)?.cgColor ?? accent.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let label = NSAttributedString(string: "CTO", attributes: attrs)
        let size = label.size()
        let textPoint = NSPoint(
            x: badgeRect.midX - size.width / 2,
            y: badgeRect.midY - size.height / 2 + 0.3
        )
        label.draw(at: textPoint)
    }
}

/// Draws a subtle dashed accent trail between drag start and end points during a virtual drag cue.
public final class CTOVirtualCursorDragTrailView: NSView {
    public var startPoint: NSPoint = .zero
    public var endPoint: NSPoint = .zero

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    public required init?(coder: NSCoder) { nil }

    public override var isOpaque: Bool { false }

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setAllowsAntialiasing(true)
        let accent = WorkspaceTheme.accent

        // Dashed vector line from start to end
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(4.0)
        ctx.setLineCap(.round)
        ctx.setLineDash(phase: 0, lengths: [6, 5])
        ctx.move(to: startPoint)
        ctx.addLine(to: endPoint)
        ctx.strokePath()

        ctx.setStrokeColor(accent.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(2.2)
        ctx.setLineDash(phase: 0, lengths: [6, 5])
        ctx.move(to: startPoint)
        ctx.addLine(to: endPoint)
        ctx.strokePath()
        ctx.restoreGState()

        // Start anchor dot
        let dotRect = CGRect(x: startPoint.x - 4.5, y: startPoint.y - 4.5, width: 9, height: 9)
        ctx.setFillColor(accent.cgColor)
        ctx.fillEllipse(in: dotRect)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: dotRect)
    }
}
