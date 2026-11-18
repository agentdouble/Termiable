/// Immutable scrollback storage. Repeated empty cells at the right edge are stored once.
/// Screen rows stay uncompressed so editing and cursor movement keep their direct access.
struct HistoryLine {
    let line: ScreenLine
    var cells: [Cell] { line.cells }
    private let columns: Int
    private let padding: CellStyle

    init(_ row: ScreenLine) {
        let line = row.cells
        columns = line.count
        let minimumPadding = max(8, line.count / 2)
        guard let last = line.last, last.text.isEmpty, last.width == 1,
              line.count >= minimumPadding,
              line[line.count - minimumPadding].isEmpty(matching: last) else {
            self.line = row
            padding = CellStyle()
            return
        }
        padding = last.style
        var end = line.count
        while end > 0, line[end - 1].isEmpty(matching: last) { end -= 1 }
        // Only copy when at least half the row can be saved. Dense logs keep their fast path.
        var stored = row
        if line.count - end >= minimumPadding { stored.cells = Array(line[..<end]) }
        self.line = stored
    }

    func expanded() -> [Cell] {
        guard cells.count < columns else { return cells }
        var line = cells
        line.reserveCapacity(columns)
        line.append(contentsOf: repeatElement(Cell(style: padding), count: columns - cells.count))
        return line
    }
}
