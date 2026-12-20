import XCTest
@testable import AgentsCore
import AppUI

final class ClaudeCodeIntegrationTests: XCTestCase {
    func testNativeStatusAcceptsAPlainTitle() {
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "Review layout", reportedStatus: true), "Review layout")
        XCTAssertNil(ClaudeCodeIntegration.conversation(in: "Claude Code", reportedStatus: true))
        XCTAssertNil(ClaudeCodeIntegration.conversation(in: "Review layout", reportedStatus: false))
    }

    func testLegacyStatusAcceptsClaudeTitleMarkers() {
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "✳ Review layout", reportedStatus: false), "Review layout")
        XCTAssertEqual(ClaudeCodeIntegration.conversation(in: "◐ Review layout", reportedStatus: false), "Review layout")
    }
}
