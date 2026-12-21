import AppKit

/// Thin horizontal divider between the workspace outline and the bottom Agents panel.
/// Draws a crisp 1px border line centered inside a 7px draggable hit strip.
final class SidebarHorizontalDivider: NSView {
    var isResizable = false {
        didSet {
            guard oldValue != isResizable else { return }
            window?.invalidateCursorRects(for: self)
            if !isResizable {
                isHovered = false
                isDragging = false
            }
        }
    }
    var onDragDelta: ((CGFloat) -> Void)?
    var onResetHeight: (() -> Void)?

    private var isHovered = false { didSet { needsDisplay = true } }
    private var isDragging = false { didSet { needsDisplay = true } }
    private var dragStartScreenY: CGFloat = 0
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isResizable {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        if isResizable { isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        guard isResizable else { return }
        if event.clickCount == 2 {
            onResetHeight?()
            return
        }
        isDragging = true
        dragStartScreenY = NSEvent.mouseLocation.y
    }

    override func mouseDragged(with event: NSEvent) {
        guard isResizable, isDragging else { return }
        let currentY = NSEvent.mouseLocation.y
        let delta = currentY - dragStartScreenY
        guard abs(delta) >= 0.5 else { return }
        dragStartScreenY = currentY
        onDragDelta?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isHovered = isResizable && bounds.contains(point)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor
        if isDragging {
            color = WorkspaceTheme.accent
        } else if isHovered && isResizable {
            color = WorkspaceTheme.muted.withAlphaComponent(0.65)
        } else {
            color = WorkspaceTheme.border
        }
        color.setFill()
        let lineHeight: CGFloat = isDragging ? 2 : 1
        let y = ((bounds.height - lineHeight) / 2).rounded()
        NSRect(x: 0, y: y, width: bounds.width, height: lineHeight).fill()
    }
}
