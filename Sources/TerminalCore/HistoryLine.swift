/// Immutable scrollback storage. Repeated empty cells at the right edge are stored once.
/// Screen rows stay uncompressed so editing and cursor movement keep their direct access.
struct HistoryLine {
    private let cells: [Cell]
    private let columns: Int
    private let padding: CellStyle

    init(_ line: [Cell]) {
        columns = line.count
        let minimumPadding = max(8, line.count / 2)
        guard let last = line.last, last.text.isEmpty, last.width == 1,
              line.count >= minimumPadding,
              line[line.count - minimumPadding].isEmpty(matching: last) else {
            cells = line
            padding = CellStyle()
            return
        }
        padding = last.style
        var end = line.count
        while end > 0, line[end - 1].isEmpty(matching: last) { end -= 1 }
        // Only copy when at least half the row can be saved. Dense logs keep their fast path.
        cells = line.count - end >= minimumPadding ? Array(line[..<end]) : line
    }

    func expanded() -> [Cell] {
        guard cells.count < columns else { return cells }
        var line = cells
        line.reserveCapacity(columns)
        line.append(contentsOf: repeatElement(Cell(style: padding), count: columns - cells.count))
        return line
    }
}
