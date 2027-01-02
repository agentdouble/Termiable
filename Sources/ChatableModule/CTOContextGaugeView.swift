import AppKit
import AppUI

/// Compact header gauge: a small ring and `64k / 170k`. Pressing it shows the exact figures.
final class CTOContextGaugeView: NSView {
    private(set) var gauge: CTOContextGauge?
    var onPress: (() -> Void)?
    var text: String { label.stringValue }

    private let ring = CTOContextRingView()
    private let label = WorkspaceTheme.label("", size: 10.5, color: WorkspaceTheme.muted, weight: .medium)
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = WorkspaceTheme.mono(10.5, weight: .medium)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = NSStackView(views: [ring, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
            ring.widthAnchor.constraint(equalToConstant: 11),
            ring.heightAnchor.constraint(equalToConstant: 11),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Contexte du CTO")
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    func show(_ next: CTOContextGauge) {
        gauge = next
        let text = next.text
        isHidden = text == nil
        label.stringValue = text ?? ""
        let color = Self.color(for: next.level)
        label.textColor = color
        ring.isHidden = next.threshold == nil
        ring.fraction = min(1, next.ratio ?? 0)
        ring.color = color
        toolTip = next.details.joined(separator: "\n")
        setAccessibilityValue(next.details.joined(separator: ", "))
    }

    static func color(for level: CTOContextGauge.Level) -> NSColor {
        switch level {
        case .normal: WorkspaceTheme.muted
        case .warning: WorkspaceTheme.accent
        case .critical: WorkspaceTheme.attention
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered else { return }
        WorkspaceTheme.selected.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        !isHidden && frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }

    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { onPress?() } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }
}

private final class CTOContextRingView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var color: NSColor = WorkspaceTheme.muted { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) / 2 - 1
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = 2
        WorkspaceTheme.border.setStroke()
        track.stroke()

        guard fraction > 0 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        color.setStroke()
        arc.stroke()
    }
}
