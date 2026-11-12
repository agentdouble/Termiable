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

    private static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    private static let normalGlyphs = glyphCache(limit: 512)
    private static let boldGlyphs = glyphCache(limit: 256)
    private let inset: CGFloat = 10
    private let cellWidth: CGFloat = 8
    private let cellHeight: CGFloat = 18
    private var scrollback = 0
    private var anchor: Int?
    private var selection: ClosedRange<Int>?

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
        let y = rowRect(row).minY
        let baseline = y + (cellHeight - Self.font.ascender - Self.font.descender) / 2
        let hasCursor = scrollback == 0 && terminal.cursorVisible && row == terminal.cursorRow
        let cursorColumn = hasCursor ? terminal.cursorColumn : nil
        let focusedColumn = focused ? cursorColumn : nil
        let cells = line.prefix(terminal.columns)
        drawBackgrounds(cells, row: row, y: y, focusedColumn: focusedColumn, palette: palette, in: context)
        if let cursorColumn, focusedColumn == nil, cells.indices.contains(cursorColumn) {
            let rect = CGRect(x: x(for: cursorColumn), y: y, width: cellWidth, height: cellHeight)
            context.setStrokeColor(palette.foreground)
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
            let underline = style.underline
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
        case color(TerminalColor), foreground, selection

        func fill(from palette: TerminalPalette) -> CGColor {
            switch self {
            case .color(let color): return palette.color(color)
            case .foreground: return palette.foreground
            case .selection: return palette.selection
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
                if column == focusedColumn || style.inverse {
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
        let cursorPrefix = terminal.applicationCursor ? "\u{1b}O" : "\u{1b}["
        let text: String?
        switch event.keyCode {
        case 123: text = cursorPrefix + "D"
        case 124: text = cursorPrefix + "C"
        case 125: text = cursorPrefix + "B"
        case 126: text = cursorPrefix + "A"
        case 115: text = cursorPrefix + "H"
        case 119: text = cursorPrefix + "F"
        case 116: text = "\u{1b}[5~"
        case 121: text = "\u{1b}[6~"
        case 117: text = "\u{1b}[3~"
        case 51: text = "\u{7f}"
        case 36, 76: text = "\r"
        case 48: text = event.modifierFlags.contains(.shift) ? "\u{1b}[Z" : "\t"
        default: text = Self.functionKeys[event.keyCode] ?? event.characters
        }
        guard !event.modifierFlags.contains(.command), let text, !text.isEmpty else {
            super.keyDown(with: event)
            return
        }
        send(text)
    }

    private static let functionKeys: [UInt16: String] = [
        122: "\u{1b}OP", 120: "\u{1b}OQ", 99: "\u{1b}OR", 118: "\u{1b}OS",
        96: "\u{1b}[15~", 97: "\u{1b}[17~", 98: "\u{1b}[18~", 100: "\u{1b}[19~",
        101: "\u{1b}[20~", 109: "\u{1b}[21~", 103: "\u{1b}[23~", 111: "\u{1b}[24~",
    ]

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
        let delta = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? cellHeight / 2 : 1)
        guard delta != 0 else { return }
        let steps = delta > 0 ? max(1, Int(delta)) : min(-1, Int(delta))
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
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var ancestor = superview
        while let current = ancestor {
            if let terminals = current as? TerminalSplitView {
                window?.makeFirstResponder(self)
                return terminals.contextMenu()
            }
            ancestor = current.superview
        }
        return super.menu(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let index = cellIndex(for: event)
        selection = min(anchor, index)...max(anchor, index)
        needsDisplay = true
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
