import AppKit

/// Grab strip laid over the hairline between the sidebar and the workspace.
/// Wider than the line, it stays above both panes so neither their clicks nor their cursors compete with it.
final class SidebarResizeHandle: NSView {
    static let thickness: CGFloat = 9

    /// Current width when a drag starts.
    var currentWidth: (() -> CGFloat)?
    var onResize: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    /// Off while the sidebar is folded: the strip then lets every event through.
    var isResizable = true {
        didSet { if oldValue != isResizable { window?.invalidateCursorRects(for: self) } }
    }

    private var drag: (pointer: CGFloat, width: CGFloat, moved: Bool)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Largeur de la barre latérale")
        setAccessibilityIdentifier("sidebar.resize")
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isResizable || drag != nil ? super.hitTest(point) : nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isResizable { addCursorRect(bounds, cursor: .resizeLeftRight) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isResizable else { return }
        if event.clickCount == 2 {
            drag = nil
            onReset?()
            return
        }
        drag = (event.locationInWindow.x, currentWidth?() ?? 0, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let delta = event.locationInWindow.x - drag.pointer
        guard drag.moved || abs(delta) >= 1 else { return }
        self.drag?.moved = true
        // Past a limit the pointer leaves the strip: keep its cursor until the button is released.
        NSCursor.resizeLeftRight.set()
        onResize?(drag.width + delta)
    }

    override func mouseUp(with event: NSEvent) {
        let moved = drag?.moved == true
        drag = nil
        guard moved else { return }
        window?.invalidateCursorRects(for: self)
        onEnd?()
    }

    override func isAccessibilityEnabled() -> Bool { isResizable }
    override func accessibilityValue() -> Any? { currentWidth?() }
    override func accessibilityPerformIncrement() -> Bool { step(10) }
    override func accessibilityPerformDecrement() -> Bool { step(-10) }

    private func step(_ delta: CGFloat) -> Bool {
        guard isResizable, let width = currentWidth?() else { return false }
        onResize?(max(width + delta, SidebarLayout.minimumWidth))
        onEnd?()
        return true
    }
}
