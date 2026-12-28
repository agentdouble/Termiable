import AppKit
import AppUI

/// Soft pill answering a question asked by the agent.
final class ChatChoiceButton: NSButton {
    private let isRecommended: Bool
    private var isHovered = false { didSet { refreshColors() } }
    private var tracking: NSTrackingArea?

    init(_ label: String, isRecommended: Bool = false) {
        self.isRecommended = isRecommended
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        setButtonType(.momentaryChange)
        font = WorkspaceTheme.ui(12.5, weight: .medium)
        lineBreakMode = .byTruncatingTail
        title = label
        toolTip = label
        wantsLayer = true
        layer?.cornerRadius = 15
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshColors()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(super.intrinsicContentSize.width) + 26, height: 30)
    }

    private func refreshColors() {
        let fill = isRecommended ? WorkspaceTheme.text : WorkspaceTheme.messageFill
        WorkspaceTheme.fill(self, color: isHovered ? (isRecommended ? WorkspaceTheme.spark : WorkspaceTheme.border) : fill)
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: WorkspaceTheme.ui(12.5, weight: .medium),
            .foregroundColor: isRecommended ? (isHovered ? NSColor.white : WorkspaceTheme.canvas) : WorkspaceTheme.text,
        ])
    }

    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 15, yRadius: 15).fill() }
    override var focusRingMaskBounds: NSRect { bounds }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}
