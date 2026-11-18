/// Rows keep their physical buffers while full-screen scrolling rotates their logical order.
struct ScreenLines {
    private var storage: [ScreenLine]
    private var first = 0

    init(_ lines: [ScreenLine]) { storage = lines }

    var ordered: [ScreenLine] {
        guard first != 0 else { return storage }
        return Array(storage[first...] + storage[..<first])
    }

    private func index(_ row: Int) -> Int {
        let index = first + row
        return index < storage.count ? index : index - storage.count
    }

    subscript(row: Int) -> ScreenLine {
        _read { yield storage[index(row)] }
        _modify {
            let index = index(row)
            yield &storage[index]
        }
    }

    mutating func update(_ row: Int, _ edit: (inout ScreenLine) -> Void) {
        edit(&storage[index(row)])
    }

    mutating func scroll(up: Bool, top: Int, bottom: Int, count: Int, blank: ScreenLine,
                         removed: (ScreenLine) -> Void) {
        if up {
            for row in top..<(top + count) { removed(self[row]) }
        }
        if top == 0 && bottom == storage.count - 1 {
            if up {
                for row in 0..<count { self[row] = blank }
                first = (first + count) % storage.count
            } else {
                first = (first + storage.count - count) % storage.count
                for row in 0..<count { self[row] = blank }
            }
        } else if up {
            for row in top..<(bottom + 1 - count) { self[row] = self[row + count] }
            for row in (bottom + 1 - count)...bottom { self[row] = blank }
        } else {
            for row in stride(from: bottom, through: top + count, by: -1) { self[row] = self[row - count] }
            for row in top..<(top + count) { self[row] = blank }
        }
    }
}
