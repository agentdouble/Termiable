struct Cursor {
    var row = 0
    var column = 0
    var style = CellStyle()
    var wrapPending = false
    var originMode = false
}

final class Screen {
    var lines: ScreenLines
    var cursor = Cursor()
    var savedCursor = Cursor()
    var top = 0
    var bottom: Int
    var originMode = false
    var hyperlink: String?
    var kittyKeyboardStack: [Int] = []
    var lastGraphic: (text: String, width: Int)?

    init(rows: Int, columns: Int) {
        lines = ScreenLines(Array(repeating: ScreenLine(Self.blank(columns: columns)), count: rows))
        bottom = rows - 1
    }

    static func blank(columns: Int, style: CellStyle = CellStyle()) -> [Cell] {
        Array(repeating: Cell(style: style), count: columns)
    }

    func resize(rows: Int, columns: Int) -> ArraySlice<ScreenLine> {
        var lines = self.lines.ordered
        let removedCount = max(0, cursor.row - rows + 1)
        let removed = lines.prefix(removedCount)
        lines.removeFirst(removedCount)
        if lines.count > rows {
            lines.removeLast(lines.count - rows)
        }
        for index in lines.indices {
            let count = lines[index].cells.count
            if count > columns {
                lines[index].cells.removeLast(count - columns)
                lines[index].setLink(nil, in: columns..<count)
                lines[index].wrappedAt = 0
                if lines[index].cells[columns - 1].width == 2 {
                    lines[index].cells[columns - 1] = Cell()
                    lines[index].links[columns - 1] = nil
                }
            } else if count < columns {
                lines[index].cells.append(contentsOf: Self.blank(columns: columns - count))
            }
        }
        while lines.count < rows { lines.append(ScreenLine(Self.blank(columns: columns))) }
        cursor.row -= removedCount
        savedCursor.row = max(0, savedCursor.row - removedCount)
        clamp(&cursor, rows: rows, columns: columns)
        clamp(&savedCursor, rows: rows, columns: columns)
        top = 0
        bottom = rows - 1
        self.lines = ScreenLines(lines)
        return removed
    }

    func saveCursor() {
        savedCursor = cursor
        savedCursor.originMode = originMode
    }

    func restoreCursor(rows: Int, columns: Int) {
        cursor = savedCursor
        originMode = savedCursor.originMode
        clampCursor(rows: rows, columns: columns)
    }

    func clampCursor(rows: Int, columns: Int) {
        clamp(&cursor, rows: rows, columns: columns, originMode: originMode)
    }

    private func clamp(_ position: inout Cursor, rows: Int, columns: Int, originMode: Bool = false) {
        let minRow = originMode ? top : 0
        let maxRow = originMode ? bottom : rows - 1
        position.row = min(max(minRow, position.row), maxRow)
        position.column = min(max(0, position.column), columns - 1)
        position.wrapPending = false
    }
}

struct History {
    private var lines: [HistoryLine] = []
    private var oldest = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    var count: Int { lines.count }

    subscript(index: Int) -> HistoryLine {
        lines[(oldest + index) % lines.count]
    }

    mutating func append(_ line: ScreenLine) {
        guard capacity > 0 else { return }
        if lines.count < capacity {
            lines.append(HistoryLine(line))
        } else {
            lines[oldest] = HistoryLine(line)
            oldest = (oldest + 1) % capacity
        }
    }

    mutating func clear() {
        lines.removeAll()
        oldest = 0
    }
}
