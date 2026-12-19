public final class Terminal {
    public static let maximumDimension = 512

    public private(set) var columns: Int
    public private(set) var rows: Int
    public private(set) var title = ""
    public private(set) var workingDirectory = ""
    public private(set) var terminalDevice = ""
    public private(set) var programStatus: TerminalProgramStatus?
    public private(set) var applicationCursor = false
    public private(set) var applicationKeypad = false
    public private(set) var bracketedPaste = false
    public private(set) var cursorVisible = true
    public private(set) var cursorBlinking = false
    public private(set) var cursorStyle = TerminalCursorStyle.default
    public private(set) var mouseTrackingMode = MouseTrackingMode.disabled
    public private(set) var sgrMouseReporting = false
    public private(set) var alternateScroll = false
    public private(set) var focusReporting = false
    public private(set) var synchronizedOutput = false
    public private(set) var graphemeClustering = false
    public private(set) var colorSchemeReporting = false
    public private(set) var modifyOtherKeys = 0
    public var themeColors = TerminalThemeRGB()
    public var cellPixelWidth = 8
    public var cellPixelHeight = 18
    public var onClipboardCopy: ((String) -> Void)?
    public var onChatableOpen: ((String) -> Void)?

    public var isAlternateScreen: Bool { alternate != nil }
    public var cursorRow: Int { screen.cursor.row }
    public var cursorColumn: Int { screen.cursor.column }
    public var historyCount: Int { alternate == nil ? history.count : 0 }
    public var kittyKeyboardFlags: KittyKeyboardFlags {
        KittyKeyboardFlags(rawValue: screen.kittyKeyboardStack.last ?? 0)
    }

    private var parser = VTParser()
    private var primary: Screen
    private var alternate: Screen?
    private var screen: Screen { alternate ?? primary }
    private var history: History
    private var damage: ClosedRange<Int>?
    private var autowrap = true
    private var insertMode = false
    private var lineFeedNewLineMode = false
    private var originMode: Bool {
        get { screen.originMode }
        set { screen.originMode = newValue }
    }
    private var lineGraphics = [false, false]
    private var characterSet = 0
    private var tabStops: [Bool]
    private var titleStack: [String] = []

    public init(columns: Int = 80, rows: Int = 24, historyLimit: Int = 2_000) {
        self.columns = Self.dimension(columns)
        self.rows = Self.dimension(rows)
        primary = Screen(rows: self.rows, columns: self.columns)
        history = History(capacity: min(max(historyLimit, 0), 20_000))
        tabStops = Self.defaultTabStops(columns: self.columns)
        damage = 0...(self.rows - 1)
    }

    public func line(at viewportRow: Int, scrollback: Int = 0) -> [Cell] {
        guard (0..<rows).contains(viewportRow) else { return [] }
        let index = historyCount - min(max(0, scrollback), historyCount) + viewportRow
        if index < historyCount { return history[index].expanded() }
        return screen.lines[index - historyCount].cells
    }

    public func hyperlinks(at viewportRow: Int, scrollback: Int = 0) -> [Int: String] {
        guard (0..<rows).contains(viewportRow) else { return [:] }
        let index = historyCount - min(max(0, scrollback), historyCount) + viewportRow
        return storedLine(at: index).links
    }

    public func isWrapped(at viewportRow: Int, scrollback: Int = 0) -> Bool {
        guard (0..<rows).contains(viewportRow) else { return false }
        let index = historyCount - min(max(0, scrollback), historyCount) + viewportRow
        return storedLine(at: index).wrappedAt != 0
    }

    public func linkText(at viewportRow: Int, column: Int, scrollback: Int = 0) -> (text: String, offset: Int)? {
        guard (0..<rows).contains(viewportRow), (0..<columns).contains(column) else { return nil }
        let index = historyCount - min(max(0, scrollback), historyCount) + viewportRow
        let clicked = storedLine(at: index)
        guard clicked.cells.indices.contains(column), column < clicked.textWidth else { return nil }
        let clickedColumn = clicked.cells[column].width == 0 ? column - 1 : column
        guard clickedColumn >= 0, !clicked.cells[clickedColumn].text.isEmpty else { return nil }

        var first = index
        var last = index
        while first > 0, storedLine(at: first - 1).wrappedAt != 0 {
            guard index - first < 32 else { return nil }
            first -= 1
        }
        while last + 1 < historyCount + rows, storedLine(at: last).wrappedAt != 0 {
            guard last - index < 32 else { return nil }
            last += 1
        }
        var text = ""
        var offset = 0
        for lineIndex in first...last {
            let row = storedLine(at: lineIndex)
            for column in 0..<row.textWidth {
                if lineIndex == index, column == clickedColumn { offset = text.utf16.count }
                if column >= row.cells.count {
                    text.append(" ")
                } else if row.cells[column].width > 0 {
                    let glyph = row.cells[column].text
                    text.append(contentsOf: glyph.isEmpty ? " " : glyph)
                }
            }
        }
        return (text, offset)
    }

    private func storedLine(at index: Int) -> ScreenLine {
        index < historyCount ? history[index].line : screen.lines[index - historyCount]
    }

    public func text(lastLines limit: Int) -> String {
        let historyCount = self.historyCount
        let total = historyCount + rows
        let first = total - min(max(limit, 0), total)
        let lines = screen.lines
        var text = ""
        for index in first..<total {
            if index > first { text.append("\n") }
            let cells = index < historyCount ? history[index].cells : lines[index - historyCount].cells
            guard let last = cells.lastIndex(where: { cell in
                cell.width != 0 && !cell.text.isEmpty && cell.text != " " &&
                    cell.text.unicodeScalars.contains { !$0.properties.isWhitespace }
            }) else { continue }
            for cell in cells[..<last] where cell.width != 0 {
                text.append(contentsOf: cell.text.isEmpty ? " " : cell.text)
            }
            let end = cells[last].text.unicodeScalars
            if let scalar = end.last, scalar.properties.isWhitespace,
               let lastContent = end.lastIndex(where: { !$0.properties.isWhitespace }) {
                text.unicodeScalars.append(contentsOf: end[...lastContent])
            } else {
                text.append(contentsOf: cells[last].text)
            }
        }
        return text
    }

    public func consumeDamage() -> ClosedRange<Int>? {
        defer { damage = nil }
        return damage
    }

    /// Returns the Mode 2031 notification sequence for the current background polarity, if enabled.
    public func colorSchemeNotification() -> [UInt8] {
        guard colorSchemeReporting else { return [] }
        let code = themeColors.background.isLight ? 2 : 1
        return Array("\u{1b}[?997;\(code)n".utf8)
    }

    public func resize(columns: Int, rows: Int) {
        let columns = Self.dimension(columns)
        let rows = Self.dimension(rows)
        guard columns != self.columns || rows != self.rows else { return }
        for line in primary.resize(rows: rows, columns: columns) { history.append(line) }
        _ = alternate?.resize(rows: rows, columns: columns)
        if columns > tabStops.count {
            let oldCount = tabStops.count
            tabStops.append(contentsOf: (oldCount..<columns).map { $0 > 0 && $0 % 8 == 0 })
        } else if columns < tabStops.count {
            tabStops.removeLast(tabStops.count - columns)
        }
        self.columns = columns
        self.rows = rows
        damage = 0...(rows - 1)
    }

    /// Clears transient input and reporting modes left active when a PTY disconnects abruptly.
    public func resetInputModes() {
        primary.kittyKeyboardStack.removeAll()
        alternate?.kittyKeyboardStack.removeAll()
        applicationCursor = false
        applicationKeypad = false
        bracketedPaste = false
        mouseTrackingMode = .disabled
        sgrMouseReporting = false
        alternateScroll = false
        focusReporting = false
        synchronizedOutput = false
        colorSchemeReporting = false
        modifyOtherKeys = 0
    }

    /// Consumes PTY output and returns any protocol replies to send to the PTY.
    @discardableResult
    public func feed(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        process(bytes)
    }

    /// Keeps the contiguous PTY path specialized inside TerminalCore, across module boundaries.
    /// The buffer is consumed synchronously and is never retained.
    @discardableResult
    public func feed(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        process(bytes)
    }

    private func process(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        var replies: [UInt8] = []
        let previousRow = cursorRow
        var iterator = bytes.makeIterator()
        var next = iterator.next()
        while let byte = next {
            if (0x20...0x7e).contains(byte), parser.acceptsPlainASCII, !lineGraphics[characterSet] {
                next = writeASCII(byte, from: &iterator)
                continue
            }
            parser.accept(byte) { event in
                switch event {
                case .text(let scalar): put(translated(scalar))
                case .control(let control): applyControl(control)
                case .escape(let escape): applyEscape(escape)
                case .characterSet(let index, let designator): lineGraphics[index] = designator == 0x30
                case .command(let final, let params, let prefix, let intermediate):
                    applyCommand(final, params, prefix: prefix, intermediate: intermediate, replies: &replies)
                case .title(let value): title = value
                case .workingDirectory(let value): workingDirectory = value
                case .terminalDevice(let value): terminalDevice = value
                case .hyperlink(let target): screen.hyperlink = target
                case .colorQuery(let code, let terminatedByBell):
                    let rgb: TerminalRGB
                    switch code {
                    case 10: rgb = themeColors.foreground
                    case 11: rgb = themeColors.background
                    default: rgb = themeColors.cursor
                    }
                    let terminator = terminatedByBell ? "\u{7}" : "\u{1b}\\"
                    replies.append(contentsOf: "\u{1b}]\(code);rgb:\(rgb.oscHex)\(terminator)".utf8)
                case .clipboardWrite(let text):
                    onClipboardCopy?(text)
                case .xtgettcap(let names):
                    replies.append(contentsOf: XTGetTCap.reply(for: names))
                case .programStatusQuery(let terminatedByBell):
                    replies.append(contentsOf: "\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth".utf8)
                    replies.append(contentsOf: (terminatedByBell ? "\u{7}" : "\u{1b}\\").utf8)
                case .programStatus(.report(let status)): programStatus = status
                case .programStatus(.clear(let application)):
                    if application == nil || programStatus?.application == application { programStatus = nil }
                case .chatableOpen(let payload):
                    onChatableOpen?(payload)
                }
            }
            next = iterator.next()
        }
        if previousRow != cursorRow {
            invalidate(previousRow...previousRow)
            invalidate(cursorRow...cursorRow)
        }
        return replies
    }

    private static func dimension(_ value: Int) -> Int {
        min(max(1, value), maximumDimension)
    }

    private static func defaultTabStops(columns: Int) -> [Bool] {
        (0..<columns).map { $0 > 0 && $0 % 8 == 0 }
    }

    private func invalidate(_ range: ClosedRange<Int>) {
        let first = min(damage?.lowerBound ?? range.lowerBound, range.lowerBound)
        let last = max(damage?.upperBound ?? range.upperBound, range.upperBound)
        damage = first...last
    }

    private func move(row: Int, column: Int, respectScrollRegion: Bool = false) {
        let position = screen
        let minimum: Int
        let maximum: Int
        if originMode {
            minimum = position.top
            maximum = position.bottom
        } else if respectScrollRegion && (position.top...position.bottom).contains(position.cursor.row) {
            minimum = position.top
            maximum = position.bottom
        } else {
            minimum = 0
            maximum = rows - 1
        }
        let previous = position.cursor.row
        position.cursor.row = min(max(row, minimum), maximum)
        position.cursor.column = min(max(column, 0), columns - 1)
        position.cursor.wrapPending = false
        invalidate(min(previous, position.cursor.row)...max(previous, position.cursor.row))
    }

    private func lineFeed(wrappedAt: Int = 0) {
        let position = screen
        let row = position.cursor.row
        if position.lines[row].wrappedAt != wrappedAt { position.lines[row].wrappedAt = wrappedAt }
        position.cursor.wrapPending = false
        if position.cursor.row == position.bottom {
            scroll(up: true, top: position.top, bottom: position.bottom)
        } else {
            position.cursor.row = min(rows - 1, position.cursor.row + 1)
        }
    }

    private func scroll(up: Bool, top: Int, bottom: Int, count: Int = 1, saveHistory: Bool = true) {
        let position = screen
        let blank = ScreenLine(Screen.blank(columns: columns, style: position.cursor.style))
        let amount = min(count, bottom - top + 1)
        // Inline TUIs (including Codex) keep a prompt below a top-anchored scroll region.
        let recordsHistory = saveHistory && alternate == nil && top == 0
        position.lines.scroll(up: up, top: top, bottom: bottom, count: amount, blank: blank) { line in
            if recordsHistory { history.append(line) }
        }
        invalidate(top...bottom)
    }

    private func tabForward(_ count: Int = 1) {
        var column = cursorColumn
        for _ in 0..<count {
            var next = column + 1
            while next < columns - 1 && !tabStops[next] { next += 1 }
            column = min(columns - 1, next)
            if column == columns - 1 { break }
        }
        move(row: cursorRow, column: column)
    }

    private func tabBackward(_ count: Int = 1) {
        var column = cursorColumn
        for _ in 0..<count {
            var prev = column - 1
            while prev > 0 && !tabStops[prev] { prev -= 1 }
            column = max(0, prev)
            if column == 0 { break }
        }
        move(row: cursorRow, column: column)
    }

    private func applyControl(_ control: UInt8) {
        switch control {
        case 0x08: move(row: cursorRow, column: cursorColumn - 1)
        case 0x09: tabForward()
        case 0x0a...0x0c:
            if lineFeedNewLineMode { move(row: cursorRow, column: 0) }
            lineFeed()
        case 0x0d: move(row: cursorRow, column: 0)
        case 0x0e: characterSet = 1
        case 0x0f: characterSet = 0
        default: break
        }
    }

    private func applyEscape(_ escape: UInt8) {
        switch escape {
        case 0x37: screen.saveCursor()
        case 0x38: restoreCursor()
        case 0x3d: applicationKeypad = true
        case 0x3e: applicationKeypad = false
        case 0x44: lineFeed()
        case 0x45: move(row: cursorRow, column: 0); lineFeed()
        case 0x48:
            if tabStops.indices.contains(cursorColumn) { tabStops[cursorColumn] = true }
        case 0x4d:
            if cursorRow == screen.top { scroll(up: false, top: screen.top, bottom: screen.bottom) }
            else { move(row: cursorRow - 1, column: cursorColumn) }
        case 0x63: fullReset()
        default: break
        }
    }

    private func fullReset() {
        primary = Screen(rows: rows, columns: columns)
        alternate = nil
        history.clear()
        tabStops = Self.defaultTabStops(columns: columns)
        titleStack.removeAll()
        applicationCursor = false
        applicationKeypad = false
        bracketedPaste = false
        cursorVisible = true
        cursorBlinking = false
        cursorStyle = .default
        mouseTrackingMode = .disabled
        sgrMouseReporting = false
        alternateScroll = false
        focusReporting = false
        synchronizedOutput = false
        graphemeClustering = false
        colorSchemeReporting = false
        modifyOtherKeys = 0
        autowrap = true
        insertMode = false
        lineFeedNewLineMode = false
        originMode = false
        lineGraphics = [false, false]
        characterSet = 0
        damage = 0...(rows - 1)
    }

    private func softReset() {
        cursorVisible = true
        cursorBlinking = false
        cursorStyle = .default
        applicationCursor = false
        applicationKeypad = false
        autowrap = true
        insertMode = false
        originMode = false
        modifyOtherKeys = 0
        lineGraphics = [false, false]
        characterSet = 0
        screen.top = 0
        screen.bottom = rows - 1
        screen.cursor.style = CellStyle()
        screen.cursor.wrapPending = false
        screen.savedCursor = Cursor()
        screen.kittyKeyboardStack.removeAll()
        invalidate(cursorRow...cursorRow)
    }

    private func restoreCursor() {
        let previous = cursorRow
        screen.restoreCursor(rows: rows, columns: columns)
        invalidate(min(previous, cursorRow)...max(previous, cursorRow))
    }

    private func applyCommand(_ final: UInt8, _ parsed: CSIParameters, prefix: UInt8, intermediate: UInt8,
                              replies: inout [UInt8]) {
        let parameters = parsed.values
        func value(_ index: Int, default fallback: Int = 1) -> Int {
            guard index < parameters.count, let value = parameters[index], value > 0 else { return fallback }
            return min(value, 4096)
        }
        let first = parameters.first.flatMap { $0 } ?? 0
        let count = value(0)

        // Intermediate-byte commands (`$p`, ` q`, `!p`).
        if intermediate != 0 {
            guard !parsed.hasSubparameters else { return }
            switch (prefix, intermediate, final) {
            case (0x3f, 0x24, 0x70): // DECRQM private: CSI ? Ps $ p
                let status = privateModeStatus(first)
                replies.append(contentsOf: "\u{1b}[?\(first);\(status)$y".utf8)
            case (0, 0x24, 0x70): // DECRQM ANSI: CSI Ps $ p
                let status = ansiModeStatus(first)
                replies.append(contentsOf: "\u{1b}[\(first);\(status)$y".utf8)
            case (0, 0x20, 0x71): // DECSCUSR: CSI Ps SP q
                if let style = TerminalCursorStyle(decscusr: first) {
                    cursorStyle = style
                    cursorBlinking = style.blinking
                    invalidate(cursorRow...cursorRow)
                }
            case (0, 0x21, 0x70): // DECSTR: CSI ! p
                softReset()
            default: break
            }
            return
        }

        // Prefix-byte commands (`?`, `>`, `<`, `=`).
        if prefix != 0 {
            guard !parsed.hasSubparameters else { return }
            switch (prefix, final) {
            case (0x3f, 0x68), (0x3f, 0x6c): // DECSET / DECRST
                for mode in parameters {
                    if let mode { setMode(mode, enabled: final == 0x68, privateMode: true) }
                }
            case (0x3f, 0x6e): // Private DSR (`?6n` DECXCPR, `?996n` color preference)
                if first == 6 {
                    let row = max(1, cursorRow - (originMode ? screen.top : 0) + 1)
                    replies.append(contentsOf: "\u{1b}[?\(row);\(cursorColumn + 1)R".utf8)
                } else if first == 996 {
                    let code = themeColors.background.isLight ? 2 : 1
                    replies.append(contentsOf: "\u{1b}[?997;\(code)n".utf8)
                }
            case (0x3f, 0x75): // Kitty keyboard query: CSI ? u
                replies.append(contentsOf: "\u{1b}[?\(kittyKeyboardFlags.rawValue)u".utf8)
            case (0x3f, 0x6d): // XTMODKEYS query: CSI ? 4 m
                if first == 4 {
                    replies.append(contentsOf: "\u{1b}[>4;\(modifyOtherKeys)m".utf8)
                }
            case (0x3f, 0x57): // DECST8C: CSI ? 5 W
                if first == 5 { tabStops = Self.defaultTabStops(columns: columns) }
            case (0x3e, 0x63): // DA2: CSI > c
                if first == 0 { replies.append(contentsOf: "\u{1b}[>1;10;0c".utf8) }
            case (0x3e, 0x71): // XTVERSION: CSI > q
                if first == 0 { replies.append(contentsOf: "\u{1b}P>|Mimpli(1.0)\u{1b}\\".utf8) }
            case (0x3e, 0x6d): // XTMODKEYS set/reset: CSI > 4 ; Pm m / CSI > 4 m
                if first == 4 {
                    let level = parameters.count > 1 ? (parameters[1] ?? 0) : 0
                    modifyOtherKeys = (0...2).contains(level) ? level : 0
                }
            case (0x3e, 0x75): // Kitty keyboard push: CSI > flags u
                let flags = first & KittyKeyboardFlags.supportedMask
                if screen.kittyKeyboardStack.count >= 16 { screen.kittyKeyboardStack.removeFirst() }
                screen.kittyKeyboardStack.append(flags)
            case (0x3c, 0x75): // Kitty keyboard pop: CSI < count u
                let popCount = min(count, screen.kittyKeyboardStack.count)
                if popCount > 0 { screen.kittyKeyboardStack.removeLast(popCount) }
            case (0x3d, 0x75): // Kitty keyboard set: CSI = flags ; mode u
                let flags = first & KittyKeyboardFlags.supportedMask
                let mode = parameters.count > 1 ? (parameters[1] ?? 1) : 1
                let current = screen.kittyKeyboardStack.last ?? 0
                let updated: Int
                switch mode {
                case 2: updated = (current | flags) & KittyKeyboardFlags.supportedMask
                case 3: updated = current & ~flags
                default: updated = flags
                }
                if screen.kittyKeyboardStack.isEmpty { screen.kittyKeyboardStack.append(updated) }
                else { screen.kittyKeyboardStack[screen.kittyKeyboardStack.count - 1] = updated }
            default: break
            }
            return
        }

        // Standard CSI commands. Only SGR (`m`) accepts colon subparameters.
        if final == 0x6d {
            applyStyle(parsed)
            return
        }
        guard !parsed.hasSubparameters else { return }

        if final == 0x68 || final == 0x6c {
            for mode in parameters {
                if let mode { setMode(mode, enabled: final == 0x68, privateMode: false) }
            }
            return
        }

        switch final {
        case 0x41: move(row: cursorRow - count, column: cursorColumn, respectScrollRegion: true)
        case 0x42, 0x65: move(row: cursorRow + count, column: cursorColumn, respectScrollRegion: true)
        case 0x43, 0x61: move(row: cursorRow, column: cursorColumn + count)
        case 0x44: move(row: cursorRow, column: cursorColumn - count)
        case 0x45: move(row: cursorRow + count, column: 0, respectScrollRegion: true)
        case 0x46: move(row: cursorRow - count, column: 0, respectScrollRegion: true)
        case 0x47, 0x60: move(row: cursorRow, column: count - 1)
        case 0x48, 0x66: move(row: count - 1 + (originMode ? screen.top : 0), column: value(1) - 1)
        case 0x49: tabForward(count)
        case 0x5a: tabBackward(count)
        case 0x62: repeatLastGraphic(count)
        case 0x64: move(row: count - 1 + (originMode ? screen.top : 0), column: cursorColumn)
        case 0x67:
            if first == 0, tabStops.indices.contains(cursorColumn) { tabStops[cursorColumn] = false }
            else if first == 3 { tabStops = Array(repeating: false, count: columns) }
        case 0x4a: eraseDisplay(first)
        case 0x4b: eraseLine(first)
        case 0x4c, 0x4d:
            if (screen.top...screen.bottom).contains(cursorRow) {
                scroll(up: final == 0x4d, top: cursorRow, bottom: screen.bottom, count: count, saveHistory: false)
            }
        case 0x50: editCharacters(count, inserting: false)
        case 0x40: editCharacters(count, inserting: true)
        case 0x53, 0x54: scroll(up: final == 0x53, top: screen.top, bottom: screen.bottom, count: count)
        case 0x58: clear(row: cursorRow, from: cursorColumn, to: min(columns - 1, cursorColumn + count - 1))
        case 0x63:
            if first == 0 { replies.append(contentsOf: "\u{1b}[?1;2c".utf8) }
        case 0x6e:
            if first == 5 { replies.append(contentsOf: "\u{1b}[0n".utf8) }
            if first == 6 {
                let row = max(1, cursorRow - (originMode ? screen.top : 0) + 1)
                replies.append(contentsOf: "\u{1b}[\(row);\(cursorColumn + 1)R".utf8)
            }
        case 0x72:
            let top = count - 1
            let bottom = min(rows, value(1, default: rows)) - 1
            if top < bottom {
                screen.top = top
                screen.bottom = bottom
                move(row: originMode ? top : 0, column: 0)
            }
        case 0x73: screen.saveCursor()
        case 0x74: applyWindowOperation(parameters, replies: &replies)
        case 0x75: restoreCursor()
        default: break
        }
    }

    private func applyWindowOperation(_ parameters: [Int?], replies: inout [UInt8]) {
        guard let operation = parameters.first.flatMap({ $0 }) else { return }
        switch operation {
        case 14:
            replies.append(contentsOf: "\u{1b}[4;\(rows * cellPixelHeight);\(columns * cellPixelWidth)t".utf8)
        case 16:
            replies.append(contentsOf: "\u{1b}[6;\(cellPixelHeight);\(cellPixelWidth)t".utf8)
        case 18:
            replies.append(contentsOf: "\u{1b}[8;\(rows);\(columns)t".utf8)
        case 22:
            let target = parameters.count > 1 ? (parameters[1] ?? 0) : 0
            if target == 0 || target == 2 {
                if titleStack.count >= 16 { titleStack.removeFirst() }
                titleStack.append(title)
            }
        case 23:
            let target = parameters.count > 1 ? (parameters[1] ?? 0) : 0
            if (target == 0 || target == 2), let saved = titleStack.popLast() {
                title = saved
            }
        default: break
        }
    }

    private func repeatLastGraphic(_ count: Int) {
        guard let last = screen.lastGraphic else { return }
        let clamped = min(count, columns * rows)
        for _ in 0..<clamped { writeCell(last.text, width: last.width) }
    }

    private func privateModeStatus(_ mode: Int) -> Int {
        switch mode {
        case 1: return applicationCursor ? 1 : 2
        case 6: return originMode ? 1 : 2
        case 7: return autowrap ? 1 : 2
        case 12: return cursorBlinking ? 1 : 2
        case 25: return cursorVisible ? 1 : 2
        case 47, 1047, 1049: return isAlternateScreen ? 1 : 2
        case 1000: return mouseTrackingMode == .normal ? 1 : 2
        case 1002: return mouseTrackingMode == .buttonMotion ? 1 : 2
        case 1003: return mouseTrackingMode == .anyMotion ? 1 : 2
        case 1004: return focusReporting ? 1 : 2
        case 1006: return sgrMouseReporting ? 1 : 2
        case 1007: return alternateScroll ? 1 : 2
        case 1048: return 2
        case 2004: return bracketedPaste ? 1 : 2
        case 2026: return synchronizedOutput ? 1 : 2
        case 2027: return graphemeClustering ? 1 : 2
        case 2031: return colorSchemeReporting ? 1 : 2
        default: return 0
        }
    }

    private func ansiModeStatus(_ mode: Int) -> Int {
        switch mode {
        case 4: return insertMode ? 1 : 2
        case 20: return lineFeedNewLineMode ? 1 : 2
        default: return 0
        }
    }

    private func setMode(_ mode: Int, enabled: Bool, privateMode: Bool) {
        if !privateMode {
            switch mode {
            case 4: insertMode = enabled
            case 20: lineFeedNewLineMode = enabled
            default: break
            }
            return
        }
        switch mode {
        case 1: applicationCursor = enabled
        case 6:
            originMode = enabled
            move(row: enabled ? screen.top : 0, column: 0)
        case 7: autowrap = enabled
        case 12: cursorBlinking = enabled
        case 25:
            cursorVisible = enabled
            invalidate(cursorRow...cursorRow)
        case 47, 1047:
            if enabled && alternate == nil {
                alternate = Screen(rows: rows, columns: columns)
                damage = 0...(rows - 1)
            } else if !enabled && alternate != nil {
                alternate = nil
                damage = 0...(rows - 1)
            }
        case 1049:
            if enabled && alternate == nil {
                primary.saveCursor()
                alternate = Screen(rows: rows, columns: columns)
                damage = 0...(rows - 1)
            } else if !enabled && alternate != nil {
                alternate = nil
                primary.restoreCursor(rows: rows, columns: columns)
                damage = 0...(rows - 1)
            }
        case 1048:
            if enabled { screen.saveCursor() }
            else { restoreCursor() }
        case 1000, 1002, 1003:
            if enabled { mouseTrackingMode = MouseTrackingMode(rawValue: mode)! }
            else if mouseTrackingMode.rawValue == mode { mouseTrackingMode = .disabled }
        case 1004: focusReporting = enabled
        case 1006: sgrMouseReporting = enabled
        case 1007: alternateScroll = enabled
        case 2004: bracketedPaste = enabled
        case 2026: synchronizedOutput = enabled
        case 2027: graphemeClustering = enabled
        case 2031: colorSchemeReporting = enabled
        default: break
        }
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            clear(rows: (cursorRow + 1)..<rows)
        case 1:
            clear(rows: 0..<cursorRow)
            eraseLine(1)
        case 2:
            clear(rows: 0..<rows)
        case 3:
            if alternate == nil { history.clear() }
        default: break
        }
    }

    private func eraseLine(_ mode: Int) {
        switch mode {
        case 0: clear(row: cursorRow, from: cursorColumn, to: columns - 1)
        case 1: clear(row: cursorRow, from: 0, to: cursorColumn)
        case 2: clear(row: cursorRow, from: 0, to: columns - 1)
        default: break
        }
    }

    private func clear(row: Int, from: Int, to: Int) {
        if from == 0 && to == columns - 1 {
            clear(rows: row..<(row + 1))
            return
        }
        let position = screen
        let lower = from > 0 && position.lines[row].cells[from].width == 0 ? from - 1 : from
        let upper = position.lines[row].cells[to].width == 2 ? min(to + 1, columns - 1) : to
        let blank = Cell(style: position.cursor.style)
        for column in lower...upper { position.lines[row].cells[column] = blank }
        position.lines[row].setLink(nil, in: lower..<(upper + 1))
        if upper == columns - 1 { position.lines[row].wrappedAt = 0 }
        invalidate(row...row)
    }

    private func clear(rows: Range<Int>) {
        guard let last = rows.last else { return }
        let position = screen
        let blank = ScreenLine(Screen.blank(columns: columns, style: position.cursor.style))
        for row in rows { position.lines[row] = blank }
        invalidate(rows.lowerBound...last)
    }

    private func editCharacters(_ count: Int, inserting: Bool) {
        let row = cursorRow
        let column = cursorColumn
        let count = min(count, columns - column)
        let position = screen
        var rowData = position.lines[row]
        rowData.shiftLinks(at: column, count: count, inserting: inserting)
        var line = rowData.cells
        let blank = Screen.blank(columns: count, style: position.cursor.style)
        if inserting {
            line.insert(contentsOf: blank, at: column)
            line.removeLast(count)
        } else {
            line.removeSubrange(column..<(column + count))
            line.append(contentsOf: blank)
        }
        for index in line.indices {
            if line[index].width == 2 && (index + 1 == columns || line[index + 1].width != 0) {
                line[index] = Cell()
                rowData.links[index] = nil
            } else if line[index].width == 0 && (index == 0 || line[index - 1].width != 2) {
                line[index] = Cell()
                rowData.links[index] = nil
            }
        }
        rowData.cells = line
        if rowData.wrappedAt > 0 && rowData.wrappedAt < columns {
            rowData.wrappedAt = 0
        }
        position.lines[row] = rowData
        invalidate(row...row)
    }

    private func previousCellColumn() -> Int? {
        let position = screen
        let row = cursorRow
        var column = position.cursor.wrapPending ? cursorColumn : cursorColumn - 1
        if column > 0 && position.lines[row].cells[column].width == 0 { column -= 1 }
        guard column >= 0, !position.lines[row].cells[column].text.isEmpty else { return nil }
        return column
    }

    private func widenCellToTwo(row: Int, column: Int) {
        let position = screen
        guard position.lines[row].cells[column].width == 1, column + 1 < columns else { return }
        if position.lines[row].cells[column + 1].width != 1 {
            clear(row: row, from: column + 1, to: column + 1)
        }
        position.lines[row].cells[column].setWidth(2)
        position.lines[row].cells[column + 1] = Cell(style: position.lines[row].cells[column].style, width: 0)
        position.lines[row].links[column + 1] = position.lines[row].links[column]
        if position.lines[row].wrappedAt > 0 && column + 2 > position.lines[row].wrappedAt {
            position.lines[row].wrappedAt = 0
        }
        position.cursor.column = min(columns - 1, column + 2)
        position.cursor.wrapPending = column + 2 == columns
        screen.lastGraphic = (position.lines[row].cells[column].text, 2)
    }

    private func put(_ scalar: Unicode.Scalar) {
        let width = UnicodeCellWidth.scalarWidth(scalar)
        if width == 0 {
            let row = cursorRow
            guard let column = previousCellColumn() else { return }
            let position = screen
            guard position.lines[row].cells[column].text.utf8.count < 64 else { return }
            let widen = graphemeClustering
                && position.lines[row].cells[column].width == 1
                && UnicodeCellWidth.widensPreviousCell(appending: scalar, to: position.lines[row].cells[column].text)
            position.lines[row].cells[column].text.unicodeScalars.append(scalar)
            if widen { widenCellToTwo(row: row, column: column) }
            else { screen.lastGraphic = (position.lines[row].cells[column].text, position.lines[row].cells[column].width) }
            invalidate(row...row)
            return
        }
        if graphemeClustering, let column = previousCellColumn() {
            let position = screen
            let row = cursorRow
            let previousText = position.lines[row].cells[column].text
            let decision = UnicodeCellWidth.shouldJoin(scalar, onto: previousText)
            if decision.join, previousText.utf8.count < 64 {
                position.lines[row].cells[column].text.unicodeScalars.append(scalar)
                if decision.widenToTwo && position.lines[row].cells[column].width == 1 {
                    widenCellToTwo(row: row, column: column)
                } else {
                    screen.lastGraphic = (position.lines[row].cells[column].text, position.lines[row].cells[column].width)
                }
                invalidate(row...row)
                return
            }
        }
        let text = String(scalar)
        writeCell(text, width: width)
        screen.lastGraphic = (text, width)
    }

    private static let ascii = (UInt8(0x20)...0x7e).map { String(Unicode.Scalar($0)) }

    private func writeASCII<I: IteratorProtocol>(_ first: UInt8, from iterator: inout I) -> UInt8?
    where I.Element == UInt8 {
        let position = screen
        let start = position.cursor.column
        let row = position.cursor.row
        if insertMode || position.cursor.wrapPending || position.lines[row].cells[start].width != 1 {
            let text = Self.ascii[Int(first - 0x20)]
            writeCell(text, width: 1)
            position.lastGraphic = (text, 1)
            return iterator.next()
        }

        let style = position.cursor.style
        let hyperlink = position.hyperlink
        var column = start
        var lastByte = first
        var next: UInt8? = first
        position.lines.update(row) { line in
            line.cells.withUnsafeMutableBufferPointer { cells in
                while column < cells.count, let byte = next, (0x20...0x7e).contains(byte), cells[column].width == 1 {
                    cells[column] = Cell(text: Self.ascii[Int(byte - 0x20)], style: style)
                    lastByte = byte
                    column += 1
                    next = iterator.next()
                }
            }
            line.setLink(hyperlink, in: start..<column)
            if line.wrappedAt > 0 && column > line.wrappedAt {
                line.wrappedAt = 0
            }
        }
        position.lastGraphic = (Self.ascii[Int(lastByte - 0x20)], 1)
        position.cursor.column = min(columns - 1, column)
        position.cursor.wrapPending = column == columns
        invalidate(row...row)
        return next
    }

    private func writeCell(_ text: String, width: Int) {
        guard width <= columns else { return }
        let position = screen
        if position.cursor.wrapPending || cursorColumn + width > columns {
            guard autowrap || width == 1 else { return }
            if autowrap {
                let wrapColumn = position.cursor.wrapPending ? columns : cursorColumn
                position.cursor.column = 0
                lineFeed(wrappedAt: wrapColumn)
            }
        }
        let row = cursorRow
        let column = cursorColumn
        if insertMode { editCharacters(width, inserting: true) }
        if position.lines[row].cells[column].width != 1 ||
            (width == 2 && position.lines[row].cells[column + 1].width == 2) {
            clear(row: row, from: column, to: column + width - 1)
        }
        position.lines[row].cells[column] = Cell(text: text, style: position.cursor.style, width: UInt8(width))
        if width == 2 { position.lines[row].cells[column + 1] = Cell(style: position.cursor.style, width: 0) }
        if position.hyperlink != nil || !position.lines[row].links.isEmpty {
            position.lines[row].setLink(position.hyperlink, in: column..<(column + width))
        }
        if position.lines[row].wrappedAt > 0 && column + width > position.lines[row].wrappedAt {
            position.lines[row].wrappedAt = 0
        }
        position.cursor.column = min(columns - 1, column + width)
        position.cursor.wrapPending = column + width == columns
        invalidate(row...row)
    }

    private static let decGraphics = Array("◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".unicodeScalars)

    private func translated(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        guard (0x60...0x7e).contains(scalar.value), lineGraphics[characterSet] else { return scalar }
        return Self.decGraphics[Int(scalar.value - 0x60)]
    }

    private func applyStyle(_ parsed: CSIParameters) {
        let values = parsed.values
        guard !values.isEmpty else {
            screen.cursor.style = CellStyle()
            return
        }
        var style = screen.cursor.style
        var index = 0
        while index < values.count {
            let current = index
            let code = values[index] ?? 0
            index += 1
            let subs = parsed.subparameters[current]
            switch code {
            case 0: style = CellStyle()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4:
                if let subs, !subs.isEmpty {
                    let kind = subs[0] ?? 1
                    style.underlineStyle = UnderlineStyle(rawValue: UInt8(clamping: kind)) ?? .single
                } else {
                    style.underlineStyle = .single
                }
            case 7: style.inverse = true
            case 8: style.hidden = true
            case 9: style.strikethrough = true
            case 21: style.underlineStyle = .double
            case 22:
                style.bold = false
                style.dim = false
            case 23: style.italic = false
            case 24: style.underlineStyle = .none
            case 27: style.inverse = false
            case 28: style.hidden = false
            case 29: style.strikethrough = false
            case 30...37: style.foreground = .indexed(UInt8(code - 30))
            case 39: style.foreground = nil
            case 40...47: style.background = .indexed(UInt8(code - 40))
            case 49: style.background = nil
            case 53: style.overline = true
            case 55: style.overline = false
            case 59: break
            case 90...97: style.foreground = .indexed(UInt8(code - 90 + 8))
            case 100...107: style.background = .indexed(UInt8(code - 100 + 8))
            case 38, 48, 58:
                let parsedColor: TerminalColor?
                if let subs {
                    parsedColor = Self.extendedColor(fromSubparameters: subs)
                } else {
                    parsedColor = Self.extendedColor(from: values, index: &index)
                }
                if let parsedColor {
                    if code == 38 { style.foreground = parsedColor }
                    else if code == 48 { style.background = parsedColor }
                    // SGR 58 (underline color) is consumed cleanly so its arguments never leak.
                }
            default: break
            }
        }
        screen.cursor.style = style
    }

    private static func extendedColor(fromSubparameters subs: [Int?]) -> TerminalColor? {
        guard let mode = subs.first.flatMap({ $0 }) else { return nil }
        switch mode {
        case 5:
            guard subs.count >= 2 else { return nil }
            return .indexed(UInt8(clamping: subs[1] ?? 0))
        case 2:
            // Standard ITU T.416 form `38:2:cs:r:g:b` (5 subparams) and legacy `38:2:r:g:b` (4 subparams).
            if subs.count >= 5 {
                return .rgb(UInt8(clamping: subs[2] ?? 0), UInt8(clamping: subs[3] ?? 0), UInt8(clamping: subs[4] ?? 0))
            }
            if subs.count == 4 {
                return .rgb(UInt8(clamping: subs[1] ?? 0), UInt8(clamping: subs[2] ?? 0), UInt8(clamping: subs[3] ?? 0))
            }
            return nil
        default:
            return nil
        }
    }

    private static func extendedColor(from values: [Int?], index: inout Int) -> TerminalColor? {
        guard index < values.count else { return nil }
        let mode = values[index] ?? 0
        index += 1
        let components = mode == 2 ? 3 : (mode == 5 ? 1 : 0)
        guard components > 0, index + components <= values.count else {
            index = values.count
            return nil
        }
        let color: TerminalColor = mode == 2
            ? .rgb(UInt8(clamping: values[index] ?? 0), UInt8(clamping: values[index + 1] ?? 0),
                   UInt8(clamping: values[index + 2] ?? 0))
            : .indexed(UInt8(clamping: values[index] ?? 0))
        index += components
        return color
    }
}
