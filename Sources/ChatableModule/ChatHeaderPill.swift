import AppKit
import AppUI

/// Icon, title and optional state marks in the chat header: plain text, or a button once it has an action.
final class ChatHeaderPill: NSView {
    struct Mark: Equatable {
        let symbol: String
        let color: NSColor
    }

    /// Setting an action turns the badge into a button.
    var onPress: (() -> Void)? { didSet { syncInteraction() } }
    var title: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            syncAccessibilityLabel()
        }
    }

    /// Says what the button opens; the title alone would not.
    var accessibilityName = "" { didSet { syncAccessibilityLabel() } }
    /// Small symbols between the title and the chevron, for modes worth noticing.
    var marks: [Mark] = [] { didSet { if marks != oldValue { rebuildMarks() } } }

    private let marksStack = NSStackView()
    private let label = WorkspaceTheme.label("", size: 11.5, color: WorkspaceTheme.muted, weight: .medium)
    private let icon = NSImageView()
    private let chevron = NSImageView()
    private var leading: NSLayoutConstraint?
    private var trailing: NSLayoutConstraint?
    private var tracking: NSTrackingArea?
    private var isHovered = false { didSet { needsDisplay = true; syncColors() } }

    init(symbol: String, truncates: Bool = true) {
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        chevron.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        for image in [icon, chevron] {
            image.setContentHuggingPriority(.required, for: .horizontal)
            image.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        marksStack.spacing = 4
        marksStack.isHidden = true
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(truncates ? .defaultLow : .required, for: .horizontal)

        let stack = NSStackView(views: [icon, label, marksStack, chevron])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        self.leading = leading
        self.trailing = trailing
        NSLayoutConstraint.activate([
            leading, trailing,
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        syncInteraction()
    }

    required init?(coder: NSCoder) { nil }

    private func syncInteraction() {
        let isButton = onPress != nil
        chevron.isHidden = !isButton
        leading?.constant = isButton ? 8 : 0
        trailing?.constant = isButton ? -8 : 0
        setAccessibilityElement(isButton)
        setAccessibilityRole(isButton ? .button : .group)
        needsDisplay = true
        syncAccessibilityLabel()
        syncColors()
    }

    private func syncAccessibilityLabel() {
        setAccessibilityLabel(onPress == nil ? nil : "\(accessibilityName) : \(title)")
    }

    private func rebuildMarks() {
        marksStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for mark in marks {
            let view = NSImageView()
            view.image = NSImage(systemSymbolName: mark.symbol, accessibilityDescription: nil)
            view.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            view.contentTintColor = mark.color
            marksStack.addArrangedSubview(view)
        }
        marksStack.isHidden = marks.isEmpty
    }

    private func syncColors() {
        let color = onPress == nil ? WorkspaceTheme.muted : WorkspaceTheme.text
        label.textColor = color
        icon.contentTintColor = isHovered && onPress != nil ? WorkspaceTheme.accent : WorkspaceTheme.muted
        chevron.contentTintColor = isHovered ? WorkspaceTheme.accent : WorkspaceTheme.muted
    }

    override func draw(_ dirtyRect: NSRect) {
        guard onPress != nil else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (isHovered ? WorkspaceTheme.selected : WorkspaceTheme.canvas).setFill()
        path.fill()
        (isHovered ? WorkspaceTheme.accent : WorkspaceTheme.border).setStroke()
        path.stroke()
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

    /// The whole pill is one target, including its label and icons.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard onPress != nil else { return super.hitTest(point) }
        return !isHidden && frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        if onPress == nil { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let onPress else { return super.mouseUp(with: event) }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }

    override var acceptsFirstResponder: Bool { onPress != nil && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }

    override func keyDown(with event: NSEvent) {
        if let onPress, event.charactersIgnoringModifiers == " " { onPress() } else { super.keyDown(with: event) }
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}
