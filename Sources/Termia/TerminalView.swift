import AppKit
import CoreText
import TerminalCore

final class TerminalView: NSView {
    let terminal: Terminal
    var onInput: ((Data) -> Void)?
    var onResize: ((Int, Int) -> Void)?

    private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    private let normalGlyphs = NSCache<NSString, CTLine>()
    private let boldGlyphs = NSCache<NSString, CTLine>()
    private let inset: CGFloat = 10
    private let cellWidth: CGFloat = 8
    private let cellHeight: CGFloat = 18
    private var scrollback = 0
    private var anchor: Int?
    private var selection: ClosedRange<Int>?

    init(terminal: Terminal) {
        self.terminal = terminal
        super.init(frame: .zero)
        normalGlyphs.countLimit = 512
        boldGlyphs.countLimit = 256
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func becomeFirstResponder() -> Bool {
        invalidateCursor()
        return true
    }

    override func resignFirstResponder() -> Bool {
        invalidateCursor()
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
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

    func refresh() {
        let damage = terminal.consumeDamage()
        if scrollback > terminal.historyCount {
            scrollback = terminal.historyCount
            selection = nil
            needsDisplay = true
        }
        guard let damage else { return }
        if scrollback > 0 {
            needsDisplay = true
        } else {
            setNeedsDisplay(rowRect(damage.lowerBound).union(rowRect(damage.upperBound)))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(TerminalPalette.background)
        context.fill(dirtyRect)
        let first = max(0, Int(floor((bounds.maxY - inset - dirtyRect.maxY) / cellHeight)))
        let last = min(terminal.rows - 1, Int(floor((bounds.maxY - inset - dirtyRect.minY) / cellHeight)))
        guard first <= last else { return }
        context.textMatrix = .identity
        for row in first...last { draw(row: row, in: context) }
    }

    private func draw(row: Int, in context: CGContext) {
        let line = terminal.line(at: row, scrollback: scrollback)
        let y = rowRect(row).minY
        let baseline = y + (cellHeight - font.ascender - font.descender) / 2
        let hasCursor = scrollback == 0 && terminal.cursorVisible && row == terminal.cursorRow
        let cursorFocused = hasCursor && window?.isKeyWindow == true && window?.firstResponder === self
        let cells = line.prefix(terminal.columns)
        for (column, cell) in cells.enumerated() {
            let selected = selection?.contains(row * terminal.columns + column) == true
            let cursor = hasCursor && column == terminal.cursorColumn
            let rect = CGRect(x: inset + CGFloat(column) * cellWidth, y: y, width: cellWidth, height: cellHeight)
            if (cursor && cursorFocused) || cell.style.inverse {
                context.setFillColor(TerminalPalette.color(cell.style.foreground) ?? TerminalPalette.foreground)
                context.fill(rect)
            } else if selected {
                context.setFillColor(TerminalPalette.selection)
                context.fill(rect)
            } else if let background = TerminalPalette.color(cell.style.background) {
                context.setFillColor(background)
                context.fill(rect)
            }
            if cursor && !cursorFocused {
                context.setStrokeColor(TerminalPalette.foreground)
                context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
            }
        }
        for (column, cell) in cells.enumerated() {
            guard cell.width > 0, !cell.text.isEmpty || cell.style.underline else { continue }
            let x = inset + CGFloat(column) * cellWidth
            if (cursorFocused && column == terminal.cursorColumn) || cell.style.inverse {
                context.setFillColor(TerminalPalette.color(cell.style.background) ?? TerminalPalette.background)
            } else {
                context.setFillColor(TerminalPalette.color(cell.style.foreground) ?? TerminalPalette.foreground)
            }
            if !cell.text.isEmpty && cell.text != " " {
                let width = cellWidth * CGFloat(cell.width)
                context.saveGState()
                context.clip(to: CGRect(x: x, y: y, width: width, height: cellHeight))
                context.textPosition = CGPoint(x: x, y: baseline)
                CTLineDraw(glyph(for: cell), context)
                context.restoreGState()
            }
            if cell.style.underline {
                context.fill(CGRect(x: x, y: y + 2, width: cellWidth * CGFloat(cell.width), height: 1))
            }
        }
    }

    private func glyph(for cell: Cell) -> CTLine {
        let cache = cell.style.bold ? boldGlyphs : normalGlyphs
        let key = cell.text as NSString
        if let glyph = cache.object(forKey: key) { return glyph }
        let text = NSAttributedString(string: cell.text, attributes: [
            .font: cell.style.bold ? boldFont : font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
        let glyph = CTLineCreateWithAttributedString(text)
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
        guard scrollback != offset else { return }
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
