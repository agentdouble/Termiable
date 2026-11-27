import AppKit
import CoreText
import TerminalCore

final class TerminalView: NSView {
    let terminal: Terminal
    private let appearanceStyle: TerminalAppearance
    private let interactive: Bool
    var onInput: ((Data) -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onCreateProject: (() -> Void)?
    var onOpenInFinder: (() -> Void)?
    var onOpenLink: (URL) -> Void = TerminalLinks.open

    private static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    private static let normalGlyphs = glyphCache(limit: 512)
    private static let boldGlyphs = glyphCache(limit: 256)
    private let inset: CGFloat = 10
    private let cellWidth: CGFloat = 8
    private let cellHeight: CGFloat = 18
    private var scrollback = 0
    private var scrollInput = TerminalScrollInput()
    private var anchor: Int?
    private var selection: ClosedRange<Int>?
    private var pressedLink: URL?

    init(terminal: Terminal, appearance: TerminalAppearance = TerminalAppearance(), interactive: Bool = true) {
        self.terminal = terminal
        appearanceStyle = appearance
        self.interactive = interactive
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(interactive ? .textArea : .image)
        setAccessibilityLabel(interactive ? "Terminal" : "Terminal theme preview")
        appearance.attach(self)
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { interactive }
    override var isOpaque: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    override func accessibilityPerformPress() -> Bool {
        guard interactive else { return false }
        return window?.makeFirstResponder(self) ?? false
    }

    override func becomeFirstResponder() -> Bool {
        invalidateCursor()
        onFocusChanged?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        invalidateCursor()
        onFocusChanged?(false)
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width > 0, newSize.height > 0 else { return }
        let columns = min(Terminal.maximumDimension, max(1, Int((newSize.width - 2 * inset) / cellWidth)))
        let rows = min(Terminal.maximumDimension, max(1, Int((newSize.height - 2 * inset) / cellHeight)))
        guard columns != terminal.columns || rows != terminal.rows else { return }
        terminal.resize(columns: columns, rows: rows)
        scrollback = min(scrollback, terminal.historyCount)
        selection = nil
        anchor = nil
        onResize?(columns, rows)
        needsDisplay = true
    }

    func refresh(damage: ClosedRange<Int>?) {
        if scrollback > terminal.historyCount {
            scrollback = terminal.historyCount
            selection = nil
            needsDisplay = true
        }
        guard let damage else { return }
        if scrollback > 0 {
            needsDisplay = true
        } else {
            let rect = rowRect(damage.lowerBound).union(rowRect(damage.upperBound))
            setNeedsDisplay(rect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = appearanceStyle.palette
        context.setFillColor(palette.background)
        context.fill(dirtyRect)
        let top = bounds.maxY - inset
        let first = max(0, Int(floor((top - dirtyRect.maxY) / cellHeight)))
        let last = min(terminal.rows - 1, Int(ceil((top - dirtyRect.minY) / cellHeight)) - 1)
        guard first <= last else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        for row in first...last { draw(row: row, focused: focused, palette: palette, in: context) }
    }

    private func draw(row: Int, focused: Bool, palette: TerminalPalette, in context: CGContext) {
        context.setAlpha(1)
        let line = terminal.line(at: row, scrollback: scrollback)
        let links = terminal.hyperlinks(at: row, scrollback: scrollback)
        let y = rowRect(row).minY
        let baseline = y + (cellHeight - Self.font.ascender - Self.font.descender) / 2
        let hasCursor = scrollback == 0 && terminal.cursorVisible && row == terminal.cursorRow
        let cursorColumn = hasCursor ? terminal.cursorColumn : nil
        let focusedColumn = focused ? cursorColumn : nil
        let cells = line.prefix(terminal.columns)
        drawBackgrounds(cells, row: row, y: y, focusedColumn: focusedColumn, palette: palette, in: context)
        if let cursorColumn, focusedColumn == nil, cells.indices.contains(cursorColumn) {
            let rect = CGRect(x: x(for: cursorColumn), y: y, width: cellWidth, height: cellHeight)
            context.setStrokeColor(palette.cursor ?? palette.foreground)
            context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        }

        var lastColor: TerminalColor?
        var lastInverted = false
        var lastDim = false
        context.setFillColor(palette.foreground)
        for (column, cell) in cells.enumerated() {
            let columns = cell.width
            guard columns > 0 else { continue }
            let text = cell.text
            let style = cell.style
            let hasGlyph = !text.isEmpty && text != " "
            let underline = style.underline || (!links.isEmpty && links[column] != nil)
            guard hasGlyph || underline else { continue }
            let x = x(for: column)
            let width = cellWidth * CGFloat(columns)
            let inverted = column == focusedColumn || style.inverse
            let color = inverted ? style.background : style.foreground
            if style.dim != lastDim {
                // SGR 2 affects text and decorations, never the cell background.
                context.setAlpha(style.dim ? 0.65 : 1)
                lastDim = style.dim
            }
            if color != lastColor || inverted != lastInverted {
                let fallback = inverted ? palette.background : palette.foreground
                context.setFillColor(color.map(palette.color) ?? fallback)
                lastColor = color
                lastInverted = inverted
            }
            if hasGlyph {
                context.saveGState()
                context.clip(to: CGRect(x: x, y: y, width: width, height: cellHeight))
                context.textPosition = CGPoint(x: x, y: baseline)
                CTLineDraw(Self.glyph(for: text, bold: style.bold), context)
                context.restoreGState()
            }
            if underline {
                context.fill(CGRect(x: x, y: y + 2, width: width, height: 1))
            }
        }
    }

    private enum Background: Equatable {
        case color(TerminalColor), foreground, selection, cursor

        func fill(from palette: TerminalPalette) -> CGColor {
            switch self {
            case .color(let color): return palette.color(color)
            case .foreground: return palette.foreground
            case .selection: return palette.selection
            case .cursor: return palette.cursor ?? palette.foreground
            }
        }
    }

    private func drawBackgrounds(_ cells: ArraySlice<Cell>, row: Int, y: CGFloat,
                                 focusedColumn: Int?, palette: TerminalPalette, in context: CGContext) {
        let rowStart = row * terminal.columns
        var start = 0
        var current: Background?
        // The extra iteration flushes the last colored span.
        for column in 0...cells.count {
            var next: Background?
            if column < cells.count {
                let style = cells[column].style
                if column == focusedColumn, palette.cursor != nil {
                    next = .cursor
                } else if column == focusedColumn || style.inverse {
                    next = style.foreground.map(Background.color) ?? .foreground
                } else if selection?.contains(rowStart + column) == true {
                    next = .selection
                } else {
                    next = style.background.map(Background.color)
                }
            }
            guard next != current else { continue }
            if let current {
                context.setFillColor(current.fill(from: palette))
                context.fill(CGRect(x: x(for: start), y: y,
                                    width: CGFloat(column - start) * cellWidth, height: cellHeight))
            }
            current = next
            start = column
        }
    }

    private func x(for column: Int) -> CGFloat {
        inset + CGFloat(column) * cellWidth
    }

    private static func glyphCache(limit: Int) -> NSCache<NSString, CTLine> {
        let cache = NSCache<NSString, CTLine>()
        cache.countLimit = limit
        return cache
    }

    private static func glyph(for text: String, bold: Bool) -> CTLine {
        let cache = bold ? boldGlyphs : normalGlyphs
        let key = text as NSString
        if let glyph = cache.object(forKey: key) { return glyph }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: bold ? boldFont : font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        let glyph = CTLineCreateWithAttributedString(attributed)
        cache.setObject(glyph, forKey: key)
        return glyph
    }

    private func rowRect(_ row: Int) -> CGRect {
        CGRect(x: 0, y: bounds.maxY - inset - CGFloat(row + 1) * cellHeight,
               width: bounds.width, height: cellHeight)
    }

    func invalidateCursor() {
        setNeedsDisplay(rowRect(terminal.cursorRow))
    }

    override func keyDown(with event: NSEvent) {
        guard let text = TerminalKeyboard.text(for: event, applicationCursor: terminal.applicationCursor),
              !text.isEmpty else {
            super.keyDown(with: event)
            return
        }
        send(text)
    }

    private func send(_ text: String) {
        if scrollback != 0 || selection != nil {
            scrollback = 0
            selection = nil
            anchor = nil
            needsDisplay = true
        }
        onInput?(Data(text.utf8))
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactive else { return }
        // AppKit maps Shift + vertical wheel to the horizontal axis.
        let delta = event.modifierFlags.contains(.shift) && event.scrollingDeltaY == 0
            ? event.scrollingDeltaX : event.scrollingDeltaY
        let steps = scrollInput.steps(delta: delta, precise: event.hasPreciseScrollingDeltas,
                                      beginsGesture: event.phase.contains(.began), rowHeight: cellHeight)
        guard steps != 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let column = min(terminal.columns, max(1, Int(floor((point.x - inset) / cellWidth)) + 1))
        let row = min(terminal.rows, max(1, Int(floor((bounds.maxY - inset - point.y) / cellHeight)) + 1))
        if let report = TerminalScrollInput.report(steps: steps, column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            // Wheel reports must not reset local scrollback as typing does.
            onInput?(report)
            return
        }
        let offset = min(terminal.historyCount, max(0, scrollback + steps))
        guard scrollback != offset else {
            super.scrollWheel(with: event)
            return
        }
        scrollback = offset
        selection = nil
        anchor = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        anchor = cellIndex(for: event)
        if selection != nil { needsDisplay = true }
        selection = nil
        pressedLink = event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command
            ? link(at: event) : nil
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedLink = nil }
        guard let pressedLink, event.modifierFlags.contains(.command), pressedLink == link(at: event) else { return }
        onOpenLink(pressedLink)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var ancestor = superview
        var paneMenu: NSMenu?
        while let current = ancestor {
            if let terminals = current as? TerminalSplitView {
                window?.makeFirstResponder(self)
                paneMenu = terminals.contextMenu()
                break
            }
            ancestor = current.superview
        }
        let existing = paneMenu ?? super.menu(for: event)
        let url = link(at: event)
        guard onOpenInFinder != nil || onCreateProject != nil || url != nil else { return existing }
        let menu = existing ?? NSMenu()
        if onOpenInFinder != nil || onCreateProject != nil {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            if onOpenInFinder != nil {
                let open = menu.addItem(withTitle: "Open in Finder", action: #selector(openInFinder), keyEquivalent: "")
                open.target = self
                open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            }
            if onCreateProject != nil {
                menu.addItem(withTitle: "Create Project from Folder", action: #selector(createProject), keyEquivalent: "").target = self
            }
        }
        guard let url else { return menu }
        if menu.numberOfItems > 0 { menu.insertItem(.separator(), at: 0) }
        let item = NSMenuItem(title: url.isFileURL ? "Reveal in Finder" : "Open Link", action: #selector(openLink(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.insertItem(item, at: 0)
        return menu
    }

    override func mouseDragged(with event: NSEvent) {
        pressedLink = nil
        guard let anchor else { return }
        let index = cellIndex(for: event)
        selection = min(anchor, index)...max(anchor, index)
        needsDisplay = true
    }

    @objc private func openLink(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { onOpenLink(url) }
    }

    @objc private func openInFinder() { onOpenInFinder?() }

    @objc private func createProject() { onCreateProject?() }

    private func link(at event: NSEvent) -> URL? {
        guard interactive else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let x = point.x - inset
        let y = bounds.maxY - inset - point.y
        guard x >= 0, y >= 0, x < CGFloat(terminal.columns) * cellWidth, y < CGFloat(terminal.rows) * cellHeight else { return nil }
        let column = Int(x / cellWidth)
        let row = Int(y / cellHeight)
        if let value = terminal.hyperlinks(at: row, scrollback: scrollback)[column] {
            return TerminalLinks.target(value)
        }
        guard let context = terminal.linkText(at: row, column: column, scrollback: scrollback) else { return nil }
        return TerminalLinks.detected(in: context.text, at: context.offset)
    }

    private func cellIndex(for event: NSEvent) -> Int {
        let point = convert(event.locationInWindow, from: nil)
        let column = min(terminal.columns - 1, max(0, Int(floor((point.x - inset) / cellWidth))))
        let row = min(terminal.rows - 1, max(0, Int(floor((bounds.maxY - inset - point.y) / cellHeight))))
        return row * terminal.columns + column
    }

    @objc func copy(_ sender: Any?) {
        guard let selection else { return }
        let columns = terminal.columns
        let first = selection.lowerBound / columns
        let last = selection.upperBound / columns
        let text = (first...last).map { row in
            let line = terminal.line(at: row, scrollback: scrollback)
            let start = row == first ? selection.lowerBound % columns : 0
            let end = row == last ? selection.upperBound % columns : columns - 1
            guard start < line.count else { return "" }
            return line[start...min(end, line.count - 1)].map { cell in
                if cell.width == 0 { return "" }
                return cell.text.isEmpty ? " " : cell.text
            }.joined().replacingOccurrences(of: " +$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        let clean = String(text.unicodeScalars.filter { scalar in
            scalar.value == 9 || scalar.value == 10 || scalar.value == 13 ||
                scalar.properties.generalCategory != .control
        })
        guard !clean.isEmpty else { return }
        if terminal.bracketedPaste {
            send("\u{1b}[200~" + clean + "\u{1b}[201~")
        } else {
            send(clean.replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r"))
        }
    }

    override func selectAll(_ sender: Any?) {
        selection = 0...(terminal.columns * terminal.rows - 1)
        needsDisplay = true
    }
}
