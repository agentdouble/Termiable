import XCTest
@testable import Termia

final class ClaudeCodeIntegrationTests: XCTestCase {
    func testNativeStatusAcceptsAPlainTitle() {
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "Review layout", nativeStatus: true), "Review layout")
        XCTAssertNil(ClaudeCodeIntegration.conversation(in: "Claude Code", nativeStatus: true))
        XCTAssertNil(ClaudeCodeIntegration.conversation(in: "Review layout", nativeStatus: false))
    }

    func testLegacyStatusAcceptsClaudeTitleMarkers() {
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "✳ Review layout", nativeStatus: false), "Review layout")
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "◐ Review layout", nativeStatus: false), "Review layout")
    }
}
