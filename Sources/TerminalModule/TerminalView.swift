import AppUI
import AgentsCore
import AppKit
import CoreText
import TerminalCore

public final class TerminalView: NSView, NSTextInputClient {
    public let terminal: Terminal
    private let appearanceStyle: TerminalAppearance
    private let interactive: Bool
    public var onInput: ((Data) -> Void)?
    public var onTerminalEvent: ((Data) -> Void)?
    public var onResize: ((Int, Int) -> Void)?
    public var onFocusChanged: ((Bool) -> Void)?
    public var onPaletteChanged: ((TerminalPalette) -> Void)?
    public var onCreateProject: (() -> Void)?
    public var onOpenInFinder: (() -> Void)?
    var onOpenLink: (URL) -> Void = TerminalLinks.open

    private static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
    private static let italicFace = makeItalicFont(from: font)
    private static let boldItalicFace = makeItalicFont(from: boldFont)
    private static let glyphCaches = [glyphCache(limit: 512), glyphCache(limit: 256),
                                      glyphCache(limit: 192), glyphCache(limit: 128)]
    private let inset: CGFloat = 10
    private let cellWidth: CGFloat = 8
    private let cellHeight: CGFloat = 18
    private var scrollback = 0
    private var scrollInput = TerminalScrollInput()
    private var anchor: Int?
    private var selection: ClosedRange<Int>?
    private var pressedLink: URL?
    private var mouseCapturedDown = false
    private var rightMouseCapturedDown = false
    private var otherMouseCapturedDown = false
    private var lastReportedMouseCell: (Int, Int)?
    private var hoverTrackingArea: NSTrackingArea?
    private var reportedFocus = false
    private var markedText = ""
    private var markedSelectedRange = NSRange(location: 0, length: 0)
    private var textInputHandled = false

    public init(terminal: Terminal, appearance: TerminalAppearance = TerminalAppearance(), interactive: Bool = true) {
        self.terminal = terminal
        appearanceStyle = appearance
        self.interactive = interactive
        terminal.themeColors = appearance.palette.themeRGB
        terminal.cellPixelWidth = Int(cellWidth)
        terminal.cellPixelHeight = Int(cellHeight)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(interactive ? .textArea : .image)
        setAccessibilityLabel(interactive ? "Terminal" : "Aperçu du thème du terminal")
        appearance.attach(self)
    }

    public required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override var acceptsFirstResponder: Bool { interactive }
    public override var isOpaque: Bool { true }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let oldWindow = window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: oldWindow)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: oldWindow)
        }
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { updateFocusState(forceUnfocused: true) }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if scrollback > terminal.historyCount {
            scrollback = terminal.historyCount
            selection = nil
            needsDisplay = true
        }
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyStateChanged),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyStateChanged),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
        updateFocusState()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea { removeTrackingArea(area) }
        guard interactive else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    public func paletteDidChange(_ palette: TerminalPalette) {
        onPaletteChanged?(palette)
        terminal.themeColors = palette.themeRGB
        needsDisplay = true
    }

    public override func accessibilityPerformPress() -> Bool {
        guard interactive else { return false }
        return window?.makeFirstResponder(self) ?? false
    }

    public override func becomeFirstResponder() -> Bool {
        invalidateCursor()
        onFocusChanged?(true)
        updateFocusState(becomingFirstResponder: true)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        invalidateCursor()
        onFocusChanged?(false)
        updateFocusState(forceUnfocused: true)
        return true
    }

    @objc private func windowKeyStateChanged(_ notification: Notification) {
        invalidateCursor()
        updateFocusState()
    }

    private func updateFocusState(becomingFirstResponder: Bool = false, forceUnfocused: Bool = false) {
        let isFocused: Bool
        if forceUnfocused {
            isFocused = false
        } else {
            let isFirst = becomingFirstResponder || window?.firstResponder === self
            isFocused = window?.isKeyWindow == true && isFirst
        }
        guard isFocused != reportedFocus else { return }
        reportedFocus = isFocused
        if terminal.focusReporting {
            emitTerminalReport(Data((isFocused ? "\u{1b}[I" : "\u{1b}[O").utf8))
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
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

    public func refresh(damage: ClosedRange<Int>?) {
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

    public override func draw(_ dirtyRect: NSRect) {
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
        let cursorShape = terminal.cursorStyle.shape
        let cells = line.prefix(terminal.columns)
        let cursorSpan = cursorColumn.flatMap { cells.indices.contains($0) ? max(1, cells[$0].width) : 1 } ?? 1
        let blockCursorRange: Range<Int>? = (focused && cursorShape == .block && cursorColumn != nil)
            ? cursorColumn!..<(min(cells.count, cursorColumn! + cursorSpan)) : nil

        drawBackgrounds(cells, row: row, y: y, blockCursorRange: blockCursorRange, palette: palette, in: context)

        if let cursorColumn, !focused, cursorShape == .block, cells.indices.contains(cursorColumn) {
            let rect = CGRect(x: x(for: cursorColumn), y: y, width: cellWidth * CGFloat(cursorSpan), height: cellHeight)
            context.setStrokeColor(palette.cursor ?? palette.foreground)
            context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        }

        var lastColor: TerminalColor?
        var lastInverted = false
        var lastDim = false
        var currentCGColor = palette.foreground
        context.setFillColor(currentCGColor)
        for (column, cell) in cells.enumerated() {
            let columns = cell.width
            guard columns > 0 else { continue }
            let text = cell.text
            let style = cell.style
            let hasGlyph = !style.hidden && !text.isEmpty && text != " "
            let underlineStyle: UnderlineStyle = style.underlineStyle != .none
                ? style.underlineStyle
                : ((!links.isEmpty && links[column] != nil) ? .single : .none)
            let hasDecoration = underlineStyle != .none || style.strikethrough || style.overline
            guard hasGlyph || hasDecoration else { continue }
            let cellX = x(for: column)
            let width = cellWidth * CGFloat(columns)
            let cellRect = CGRect(x: cellX, y: y, width: width, height: cellHeight)
            let inBlockCursor = blockCursorRange?.contains(column) == true
            let inverted = inBlockCursor || style.inverse
            let color = inverted ? style.background : style.foreground
            if style.dim != lastDim {
                // SGR 2 affects text and decorations, never the cell background.
                context.setAlpha(style.dim ? 0.65 : 1)
                lastDim = style.dim
            }
            if color != lastColor || inverted != lastInverted {
                let fallback = inverted ? palette.background : palette.foreground
                currentCGColor = color.map(palette.color) ?? fallback
                context.setFillColor(currentCGColor)
                lastColor = color
                lastInverted = inverted
            }
            if hasGlyph {
                if !TerminalGraphics.drawSymbol(text, color: currentCGColor, in: cellRect, context: context) {
                    drawGlyph(text, bold: style.bold, italic: style.italic, in: cellRect,
                              baseline: baseline, context: context)
                }
            }
            if underlineStyle != .none {
                TerminalGraphics.drawUnderline(underlineStyle, color: currentCGColor, in: cellRect, context: context)
            }
            if style.strikethrough {
                context.fill(CGRect(x: cellX, y: y + floor(cellHeight * 0.48), width: width, height: 1))
            }
            if style.overline {
                context.fill(CGRect(x: cellX, y: y + cellHeight - 1, width: width, height: 1))
            }
        }

        // Draw non-block cursors (bar / underline) above glyphs.
        if let cursorColumn, cursorShape != .block, cells.indices.contains(cursorColumn) {
            context.setAlpha(1)
            context.setFillColor(palette.cursor ?? palette.foreground)
            let cx = x(for: cursorColumn)
            if cursorShape == .bar {
                context.fill(CGRect(x: cx, y: y, width: focused ? 2 : 1, height: cellHeight))
            } else {
                context.fill(CGRect(x: cx, y: y, width: cellWidth * CGFloat(cursorSpan), height: focused ? 2 : 1))
            }
        }

        // Draw active IME / dead-key composition text inline at the cursor.
        if !markedText.isEmpty, scrollback == 0, row == terminal.cursorRow {
            drawMarkedText(at: terminal.cursorColumn, y: y, baseline: baseline, palette: palette, in: context)
        }
    }

    private func drawGlyph(_ text: String, bold: Bool, italic: Bool, in rect: CGRect,
                           baseline: CGFloat, context: CGContext) {
        let line = Self.glyph(for: text, bold: bold, italic: italic)
        context.saveGState()
        context.clip(to: rect)
        let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if advance > rect.width + 0.5, advance > 0 {
            let scale = rect.width / advance
            context.translateBy(x: rect.minX, y: baseline)
            context.scaleBy(x: scale, y: scale)
            context.textPosition = .zero
        } else {
            context.textPosition = CGPoint(x: rect.minX, y: baseline)
        }
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func drawMarkedText(at column: Int, y: CGFloat, baseline: CGFloat,
                                palette: TerminalPalette, in context: CGContext) {
        let line = Self.glyph(for: markedText, bold: false, italic: false)
        let advance = max(cellWidth, ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))))
        let cx = x(for: column)
        let maxW = max(cellWidth, bounds.maxX - inset - cx)
        let width = min(advance, maxW)
        context.saveGState()
        context.setAlpha(1)
        context.setFillColor(palette.selection)
        context.fill(CGRect(x: cx, y: y, width: width, height: cellHeight))
        context.setFillColor(palette.foreground)
        context.clip(to: CGRect(x: cx, y: y, width: width, height: cellHeight))
        context.textPosition = CGPoint(x: cx, y: baseline)
        CTLineDraw(line, context)
        context.fill(CGRect(x: cx, y: y + 1, width: width, height: 1))
        context.restoreGState()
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
                                 blockCursorRange: Range<Int>?, palette: TerminalPalette, in context: CGContext) {
        let rowStart = row * terminal.columns
        var start = 0
        var current: Background?
        // The extra iteration flushes the last colored span.
        for column in 0...cells.count {
            var next: Background?
            if column < cells.count {
                let style = cells[column].style
                let inCursor = blockCursorRange?.contains(column) == true
                if inCursor, palette.cursor != nil {
                    next = .cursor
                } else if inCursor || style.inverse {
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

    private static func makeItalicFont(from base: NSFont) -> (font: NSFont, syntheticObliqueness: CGFloat?) {
        let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        if NSFontManager.shared.traits(of: converted).contains(.italicFontMask) {
            return (converted, nil)
        }
        return (base, 0.18)
    }

    private static func glyphCache(limit: Int) -> NSCache<NSString, CTLine> {
        let cache = NSCache<NSString, CTLine>()
        cache.countLimit = limit
        return cache
    }

    private static func glyph(for text: String, bold: Bool, italic: Bool) -> CTLine {
        let cacheIndex = (bold ? 1 : 0) | (italic ? 2 : 0)
        let cache = glyphCaches[cacheIndex]
        let key = text as NSString
        if let glyph = cache.object(forKey: key) { return glyph }
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        if italic {
            let face = bold ? boldItalicFace : italicFace
            attributes[.font] = face.font
            if let slant = face.syntheticObliqueness { attributes[.obliqueness] = slant }
        } else {
            attributes[.font] = bold ? boldFont : font
        }
        let glyph = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        cache.setObject(glyph, forKey: key)
        return glyph
    }

    private func rowRect(_ row: Int) -> CGRect {
        CGRect(x: 0, y: bounds.maxY - inset - CGFloat(row + 1) * cellHeight,
               width: bounds.width, height: cellHeight)
    }

    public func invalidateCursor() {
        setNeedsDisplay(rowRect(terminal.cursorRow))
    }

    // MARK: - Keyboard & NSTextInputClient

    public override func keyDown(with event: NSEvent) {
        if !hasMarkedText(),
           let sequence = TerminalKeyboard.specialSequence(for: event, terminal: terminal),
           !sequence.isEmpty {
            send(sequence)
            return
        }
        if event.modifierFlags.contains(.command) {
            super.keyDown(with: event)
            return
        }
        textInputHandled = false
        interpretKeyEvents([event])
        if !textInputHandled && !hasMarkedText() {
            if let characters = event.characters, !characters.isEmpty {
                send(characters)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    public override func keyUp(with event: NSEvent) {
        if terminal.kittyKeyboardFlags.contains(.reportEventTypes),
           !hasMarkedText(),
           let sequence = TerminalKeyboard.specialSequence(for: event, terminal: terminal, isKeyUp: true),
           !sequence.isEmpty {
            emitTerminalReport(Data(sequence.utf8))
            return
        }
        super.keyUp(with: event)
    }

    public override func doCommand(by selector: Selector) {
        if selector == #selector(NSResponder.cancelOperation(_:)), hasMarkedText() {
            unmarkText()
        }
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if !markedText.isEmpty {
            markedText = ""
            markedSelectedRange = NSRange(location: 0, length: 0)
            invalidateCursor()
        }
        textInputHandled = true
        if !text.isEmpty { send(text) }
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedSelectedRange = selectedRange
        textInputHandled = true
        invalidateCursor()
    }

    public func unmarkText() {
        textInputHandled = true
        guard !markedText.isEmpty else { return }
        markedText = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
        invalidateCursor()
    }

    public func selectedRange() -> NSRange {
        NSRange(location: NSNotFound, length: 0)
    }

    public func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedText.utf16.count)
    }

    public func hasMarkedText() -> Bool {
        !markedText.isEmpty
    }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = CGRect(x: x(for: terminal.cursorColumn), y: rowRect(terminal.cursorRow).minY,
                          width: cellWidth, height: cellHeight)
        let windowRect = convert(rect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    public func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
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

    private func emitTerminalReport(_ data: Data) {
        (onTerminalEvent ?? onInput)?(data)
    }

    // MARK: - Pointer & Wheel

    private func cellCoordinates(for event: NSEvent) -> (column: Int, row: Int) {
        let point = convert(event.locationInWindow, from: nil)
        let column = min(terminal.columns, max(1, Int(floor((point.x - inset) / cellWidth)) + 1))
        let row = min(terminal.rows, max(1, Int(floor((bounds.maxY - inset - point.y) / cellHeight)) + 1))
        return (column, row)
    }

    private func capturesMouse(for event: NSEvent) -> Bool {
        interactive && scrollback == 0 && terminal.mouseTrackingMode != .disabled
            && !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.command)
    }

    public override func scrollWheel(with event: NSEvent) {
        guard interactive else { return }
        // AppKit maps Shift + vertical wheel to the horizontal axis.
        let delta = event.modifierFlags.contains(.shift) && event.scrollingDeltaY == 0
            ? event.scrollingDeltaX : event.scrollingDeltaY
        let steps = scrollInput.steps(delta: delta, precise: event.hasPreciseScrollingDeltas,
                                      beginsGesture: event.phase.contains(.began), rowHeight: cellHeight)
        guard steps != 0 else { return }
        let (column, row) = cellCoordinates(for: event)
        if scrollback == 0,
           let report = TerminalScrollInput.report(steps: steps, column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            // Wheel reports must not reset local scrollback as typing does.
            emitTerminalReport(report)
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

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if capturesMouse(for: event) {
            let (column, row) = cellCoordinates(for: event)
            mouseCapturedDown = true
            lastReportedMouseCell = (column, row)
            if let report = TerminalMouseInput.report(.press(button: 0), column: column, row: row,
                                                      flags: event.modifierFlags, terminal: terminal) {
                emitTerminalReport(report)
            }
            return
        }
        mouseCapturedDown = false
        pressedLink = event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command
            ? link(at: event) : nil
        if event.clickCount == 2 {
            pressedLink = nil
            anchor = nil
            selection = wordSelection(at: event)
            needsDisplay = true
            return
        }
        if event.clickCount >= 3 {
            pressedLink = nil
            anchor = nil
            let index = cellIndex(for: event)
            let rowStart = (index / terminal.columns) * terminal.columns
            selection = rowStart...(rowStart + terminal.columns - 1)
            needsDisplay = true
            return
        }
        anchor = cellIndex(for: event)
        if selection != nil { needsDisplay = true }
        selection = nil
    }

    public override func mouseDragged(with event: NSEvent) {
        if mouseCapturedDown {
            let (column, row) = cellCoordinates(for: event)
            if lastReportedMouseCell?.0 != column || lastReportedMouseCell?.1 != row {
                lastReportedMouseCell = (column, row)
                if let report = TerminalMouseInput.report(.drag(button: 0), column: column, row: row,
                                                          flags: event.modifierFlags, terminal: terminal) {
                    emitTerminalReport(report)
                }
            }
            return
        }
        pressedLink = nil
        guard let anchor else { return }
        let index = cellIndex(for: event)
        selection = min(anchor, index)...max(anchor, index)
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        if mouseCapturedDown {
            mouseCapturedDown = false
            lastReportedMouseCell = nil
            let (column, row) = cellCoordinates(for: event)
            if let report = TerminalMouseInput.report(.release(button: 0), column: column, row: row,
                                                      flags: event.modifierFlags, terminal: terminal) {
                emitTerminalReport(report)
            }
            return
        }
        defer { pressedLink = nil }
        guard let pressedLink, event.modifierFlags.contains(.command), pressedLink == link(at: event) else { return }
        onOpenLink(pressedLink)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if capturesMouse(for: event) {
            let (column, row) = cellCoordinates(for: event)
            rightMouseCapturedDown = true
            lastReportedMouseCell = (column, row)
            if let report = TerminalMouseInput.report(.press(button: 2), column: column, row: row,
                                                      flags: event.modifierFlags, terminal: terminal) {
                emitTerminalReport(report)
            }
            return
        }
        rightMouseCapturedDown = false
        super.rightMouseDown(with: event)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        guard rightMouseCapturedDown else { super.rightMouseDragged(with: event); return }
        let (column, row) = cellCoordinates(for: event)
        if lastReportedMouseCell?.0 != column || lastReportedMouseCell?.1 != row {
            lastReportedMouseCell = (column, row)
            if let report = TerminalMouseInput.report(.drag(button: 2), column: column, row: row,
                                                      flags: event.modifierFlags, terminal: terminal) {
                emitTerminalReport(report)
            }
        }
    }

    public override func rightMouseUp(with event: NSEvent) {
        guard rightMouseCapturedDown else { super.rightMouseUp(with: event); return }
        rightMouseCapturedDown = false
        lastReportedMouseCell = nil
        let (column, row) = cellCoordinates(for: event)
        if let report = TerminalMouseInput.report(.release(button: 2), column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            emitTerminalReport(report)
        }
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard capturesMouse(for: event), event.buttonNumber == 2 else {
            otherMouseCapturedDown = false
            super.otherMouseDown(with: event)
            return
        }
        otherMouseCapturedDown = true
        let (column, row) = cellCoordinates(for: event)
        lastReportedMouseCell = (column, row)
        if let report = TerminalMouseInput.report(.press(button: 1), column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            emitTerminalReport(report)
        }
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard otherMouseCapturedDown, event.buttonNumber == 2 else { super.otherMouseDragged(with: event); return }
        let (column, row) = cellCoordinates(for: event)
        if lastReportedMouseCell?.0 != column || lastReportedMouseCell?.1 != row {
            lastReportedMouseCell = (column, row)
            if let report = TerminalMouseInput.report(.drag(button: 1), column: column, row: row,
                                                      flags: event.modifierFlags, terminal: terminal) {
                emitTerminalReport(report)
            }
        }
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard otherMouseCapturedDown, event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
        otherMouseCapturedDown = false
        lastReportedMouseCell = nil
        let (column, row) = cellCoordinates(for: event)
        if let report = TerminalMouseInput.report(.release(button: 1), column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            emitTerminalReport(report)
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        guard interactive, scrollback == 0, terminal.mouseTrackingMode == .anyMotion,
              !event.modifierFlags.contains(.shift) else { return }
        let (column, row) = cellCoordinates(for: event)
        guard lastReportedMouseCell?.0 != column || lastReportedMouseCell?.1 != row else { return }
        lastReportedMouseCell = (column, row)
        if let report = TerminalMouseInput.report(.move, column: column, row: row,
                                                  flags: event.modifierFlags, terminal: terminal) {
            emitTerminalReport(report)
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        if capturesMouse(for: event) { return nil }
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
                let open = menu.addItem(withTitle: "Ouvrir dans le Finder", action: #selector(openInFinder), keyEquivalent: "")
                open.target = self
                open.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            }
            if onCreateProject != nil {
                menu.addItem(withTitle: "Créer un projet depuis ce dossier", action: #selector(createProject), keyEquivalent: "").target = self
            }
        }
        guard let url else { return menu }
        if menu.numberOfItems > 0 { menu.insertItem(.separator(), at: 0) }
        let item = NSMenuItem(title: url.isFileURL ? "Afficher dans le Finder" : "Ouvrir le lien", action: #selector(openLink(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.insertItem(item, at: 0)
        return menu
    }

    @objc private func openLink(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { onOpenLink(url) }
    }

    @objc private func openInFinder() { onOpenInFinder?() }

    @objc private func createProject() { onCreateProject?() }

    private func wordSelection(at event: NSEvent) -> ClosedRange<Int>? {
        let index = cellIndex(for: event)
        let row = index / terminal.columns
        var column = index % terminal.columns
        let line = terminal.line(at: row, scrollback: scrollback)
        guard line.indices.contains(column) else { return index...index }
        if line[column].width == 0 && column > 0 { column -= 1 }
        let rowStart = row * terminal.columns
        let isWord: (Cell) -> Bool = { cell in
            guard cell.width > 0, !cell.text.isEmpty else { return false }
            return cell.text.unicodeScalars.allSatisfy { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "." || scalar == "/"
            }
        }
        guard isWord(line[column]) else {
            let wideEnd = (line[column].width == 2 && column + 1 < line.count && line[column + 1].width == 0) ? column + 1 : column
            return (rowStart + column)...(rowStart + wideEnd)
        }
        var start = column
        var end = column
        if end + 1 < line.count && line[end + 1].width == 0 { end += 1 }
        while start > 0 {
            if line[start - 1].width == 0 {
                if start >= 2 && isWord(line[start - 2]) {
                    start -= 2
                } else {
                    break
                }
            } else if isWord(line[start - 1]) {
                start -= 1
            } else {
                break
            }
        }
        while end + 1 < line.count && isWord(line[end + 1]) {
            end += 1
            if end + 1 < line.count && line[end + 1].width == 0 { end += 1 }
        }
        return (rowStart + start)...(rowStart + end)
    }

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

    @objc public func copy(_ sender: Any?) {
        guard let selection else { return }
        let columns = terminal.columns
        let first = selection.lowerBound / columns
        let last = selection.upperBound / columns
        var result = ""
        for row in first...last {
            let line = terminal.line(at: row, scrollback: scrollback)
            let start = row == first ? selection.lowerBound % columns : 0
            let end = row == last ? selection.upperBound % columns : columns - 1
            let continuesNextRow = row < last && end == columns - 1 && terminal.isWrapped(at: row, scrollback: scrollback)
            if start < line.count {
                let raw = line[start...min(end, line.count - 1)].map { cell in
                    if cell.width == 0 { return "" }
                    return cell.text.isEmpty ? " " : cell.text
                }.joined()
                result.append(continuesNextRow ? raw : raw.replacingOccurrences(of: " +$", with: "", options: .regularExpression))
            }
            if row < last && !continuesNextRow { result.append("\n") }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result, forType: .string)
    }

    @objc public func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        let clean = String(text.unicodeScalars.filter { scalar in
            scalar.value == 9 || scalar.value == 10 || scalar.value == 13 ||
                scalar.properties.generalCategory != .control
        })
        guard !clean.isEmpty else { return }
        if terminal.bracketedPaste {
            let normalized = clean.replacingOccurrences(of: "\r\n", with: "\n")
            send("\u{1b}[200~" + normalized + "\u{1b}[201~")
        } else {
            send(clean.replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r"))
        }
    }

    public override func selectAll(_ sender: Any?) {
        selection = 0...(terminal.columns * terminal.rows - 1)
        needsDisplay = true
    }
}
