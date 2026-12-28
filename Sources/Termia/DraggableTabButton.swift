import AppKit

final class DraggableTabButton: NSButton, NSDraggingSource {
    var dragPayload: DockDrag?
    var makeMenu: (() -> NSMenu?)?
    var onMiddleClick: (() -> Void)?
    private var trackingMiddleClick = false

    override func menu(for event: NSEvent) -> NSMenu? {
        makeMenu?() ?? super.menu(for: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        trackingMiddleClick = true
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
        let shouldFire = trackingMiddleClick && bounds.contains(convert(event.locationInWindow, from: nil))
        trackingMiddleClick = false
        if shouldFire { onMiddleClick?() }
    }

    override func mouseDown(with event: NSEvent) {
        guard let dragPayload, let window else { super.mouseDown(with: event); return }
        let origin = event.locationInWindow
        highlight(true)
        defer { highlight(false) }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { performClick(nil) }
                return
            }
            guard hypot(next.locationInWindow.x - origin.x, next.locationInWindow.y - origin.y) > 4 else { continue }
            let pasteboard = NSPasteboardItem()
            guard let data = try? JSONEncoder().encode(dragPayload) else { return }
            pasteboard.setData(data, forType: DockDrag.type)
            let item = NSDraggingItem(pasteboardWriter: pasteboard)
            let image = NSImage(size: bounds.size, flipped: false) { rect in
                NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
                self.title.draw(in: rect.insetBy(dx: 8, dy: 5), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor,
                ])
                return true
            }
            item.setDraggingFrame(bounds, contents: image)
            beginDraggingSession(with: [item], event: next, source: self)
            return
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}
