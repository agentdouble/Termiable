struct Cursor {
    var row = 0
    var column = 0
    var style = CellStyle()
    var wrapPending = false
}

final class Screen {
    var lines: ScreenLines
    var cursor = Cursor()
    var savedCursor = Cursor()
    var top = 0
    var bottom: Int

    init(rows: Int, columns: Int) {
        lines = ScreenLines(Array(repeating: Self.blank(columns: columns), count: rows))
        bottom = rows - 1
    }

    static func blank(columns: Int, style: CellStyle = CellStyle()) -> [Cell] {
        Array(repeating: Cell(style: style), count: columns)
    }

    func resize(rows: Int, columns: Int) -> ArraySlice<[Cell]> {
        var lines = self.lines.ordered
        let removedCount = max(0, cursor.row - rows + 1)
        let removed = lines.prefix(removedCount)
        lines.removeFirst(removedCount)
        if lines.count > rows {
            lines.removeLast(lines.count - rows)
        }
        for index in lines.indices {
            if lines[index].count > columns {
                lines[index].removeLast(lines[index].count - columns)
                if lines[index][columns - 1].width == 2 {
                    lines[index][columns - 1] = Cell()
                }
            } else if lines[index].count < columns {
                lines[index].append(contentsOf: Self.blank(columns: columns - lines[index].count))
            }
        }
        while lines.count < rows { lines.append(Self.blank(columns: columns)) }
        cursor.row -= removedCount
        savedCursor.row = max(0, savedCursor.row - removedCount)
        clamp(&cursor, rows: rows, columns: columns)
        clamp(&savedCursor, rows: rows, columns: columns)
        top = 0
        bottom = rows - 1
        self.lines = ScreenLines(lines)
        return removed
    }

    private func clamp(_ position: inout Cursor, rows: Int, columns: Int) {
        position.row = min(position.row, rows - 1)
        position.column = min(position.column, columns - 1)
        position.wrapPending = false
    }
}

struct History {
    private var lines: [HistoryLine] = []
    private var oldest = 0
    let capacity: Int

    var count: Int { lines.count }

    subscript(index: Int) -> [Cell] {
        lines[(oldest + index) % lines.count].expanded()
    }

    mutating func append(_ line: [Cell]) {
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
