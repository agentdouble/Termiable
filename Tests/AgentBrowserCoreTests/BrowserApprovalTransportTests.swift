import XCTest
import Darwin
@testable import AgentBrowserCore

final class BrowserApprovalTransportTests: XCTestCase {
    func testApprovalCanCompleteAfterFormerControllerTimeout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let started = expectation(description: "Approval requested")
        let service = try BrowserService(profile: root, handler: { _, _, tool, _ in
            if tool == "browser_click" {
                started.fulfill()
                try await Task.sleep(nanoseconds: 36_000_000_000)
                return try BrowserTools.text(["clicked": "test-ref"])
            }
            return try BrowserTools.text([])
        })
        defer { service.stop() }
        let access = service.register(session: "approval", label: "Test")
        let click = Task.detached {
            try BrowserClient.call(access: access, tool: "browser_click", arguments: ["tab": "test-tab", "ref": "test-ref"])
        }
        await fulfillment(of: [started], timeout: 3)
        let listed = try BrowserClient.call(access: access, tool: "browser_tabs", arguments: [:])
        XCTAssertNil(listed["isError"])
        let result = try await click.value
        XCTAssertNil(result["isError"])
        XCTAssertTrue((result["content"] as? [[String: Any]])?.first?["text"] as? String == "{\"clicked\":\"test-ref\"}")
    }

    func testResponseTimeoutDoesNotClaimControllerIsUnavailable() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        var timeout = timeval(tv_sec: 0, tv_usec: 10_000)
        XCTAssertEqual(setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))), 0)
        XCTAssertThrowsError(try BrowserSocket.readMessage(pair[0])) { error in
            XCTAssertTrue(error.localizedDescription.contains("timed out"))
            XCTAssertFalse(error.localizedDescription.contains("unavailable"))
        }
    }
}
