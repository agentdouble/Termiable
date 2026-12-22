import AppUI
import AppKit

final class KanbanBoardRootView: NSView {
    var onNewTaskShortcut: (() -> Void)?
    var onArrowEnter: (() -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?
    var onVisibilityFlagChanged: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChanged?(window)
    }

    override func viewDidHide() {
        super.viewDidHide()
        onVisibilityFlagChanged?()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onVisibilityFlagChanged?()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "n" {
            onNewTaskShortcut?()
            return
        }
        if modifiers.isEmpty, [123, 124, 125, 126].contains(event.keyCode) {
            onArrowEnter?()
            return
        }
        super.keyDown(with: event)
    }
}

final class KanbanDoubleClickView: NSView {
    override var isFlipped: Bool { true }
    var onDoubleClick: (() -> Void)?
    var shouldIgnoreDoubleClick: ((NSPoint) -> Bool)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let point = convert(event.locationInWindow, from: nil)
            if shouldIgnoreDoubleClick?(point) == true { return }
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }
}

public final class KanbanBoardScrollView: NSScrollView {
    public var minimumBoardWidth: () -> CGFloat = { 0 }
    /// Extra scrolling distance, so the last columns can move out from under the task panel.
    var trailingRoom: CGFloat = 0 {
        didSet { if oldValue != trailingRoom { syncDocumentFrame() } }
    }

    public override func layout() {
        super.layout()
        syncDocumentFrame()
    }

    public func syncDocumentFrame() {
        guard let doc = documentView else { return }
        let clipSize = contentView.bounds.size
        guard clipSize.width > 0 || clipSize.height > 0 else { return }
        let targetWidth = max(clipSize.width, minimumBoardWidth()) + trailingRoom
        let targetHeight = max(clipSize.height, 0)
        if abs(doc.frame.width - targetWidth) > 0.5 ||
           abs(doc.frame.height - targetHeight) > 0.5 ||
           doc.frame.origin != .zero {
            doc.frame = NSRect(origin: .zero, size: NSSize(width: targetWidth, height: targetHeight))
            doc.needsLayout = true
            reflectScrolledClipView(contentView)
        }
        let maxX = max(0, targetWidth - clipSize.width)
        let currentX = contentView.bounds.origin.x
        if currentX > maxX + 0.5 || currentX < -0.5 {
            scrollHorizontally(to: currentX)
        }
    }

    func scrollHorizontally(to x: CGFloat) {
        let maxX = max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width)
        contentView.scroll(to: NSPoint(x: min(max(0, x), maxX), y: 0))
        reflectScrolledClipView(contentView)
    }
}

final class KanbanColumnScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        horizontalScrollElasticity = .none
    }

    required init?(coder: NSCoder) { nil }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY), let enclosing = enclosingScrollView {
            enclosing.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
