import XCTest
@testable import TerminalCore

final class ScreenLinesTests: XCTestCase {
    func testRotatedRowsAndEveryScrollRegionMatchLogicalOrder() {
        let original = (0..<8).map { ScreenLine([Cell(text: "row \($0)")]) }
        let blank = ScreenLine([Cell()])
        var lines = ScreenLines(original)
        var expected = original
        for _ in 0..<3 {
            for top in 0..<8 {
                for bottom in top..<8 {
                    for count in 1...(bottom - top + 1) {
                        for up in [true, false] {
                            for row in 0..<8 { lines[row] = original[row] }
                            expected = original
                            let snapshot = lines.ordered
                            var removed: [ScreenLine] = []
                            lines.scroll(up: up, top: top, bottom: bottom, count: count, blank: blank) {
                                removed.append($0)
                            }
                            XCTAssertEqual(removed, up ? Array(expected[top..<(top + count)]) : [])
                            let retained = up ? Array(expected[(top + count)..<(bottom + 1)])
                                : Array(expected[top..<(bottom + 1 - count)])
                            let padding = Array(repeating: blank, count: count)
                            expected.replaceSubrange(top...bottom, with: up ? retained + padding : padding + retained)
                            XCTAssertEqual(lines.ordered, expected)
                            for row in 0..<8 { XCTAssertEqual(lines[row], expected[row]) }
                            // A caller's snapshot must survive subsequent rotations and writes.
                            XCTAssertEqual(snapshot, original)
                        }
                    }
                }
            }
        }
    }
}
