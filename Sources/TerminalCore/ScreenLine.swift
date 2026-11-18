struct ScreenLine: Equatable {
    var cells: [Cell]
    var links: [Int: String] = [:]
    var wrappedAt = 0
    var textWidth: Int { wrappedAt == 0 ? cells.count : wrappedAt }

    init(_ cells: [Cell]) { self.cells = cells }

    mutating func setLink(_ link: String?, in columns: Range<Int>) {
        guard link != nil || !links.isEmpty else { return }
        for column in columns { links[column] = link }
    }

    mutating func shiftLinks(at column: Int, count: Int, inserting: Bool) {
        guard !links.isEmpty else { return }
        var shifted: [Int: String] = [:]
        for (index, link) in links {
            if index < column { shifted[index] = link }
            else if inserting, index + count < cells.count { shifted[index + count] = link }
            else if !inserting, index >= column + count { shifted[index - count] = link }
        }
        links = shifted
    }
}
