import XCTest
@testable import MimpliControlCore

final class ControlProtocolTests: XCTestCase {
    func testSchemasRejectAmbiguousOrMistypedTargets() throws {
        let id = UUID().uuidString
        try ControlTools.validate("mimpli_terminal_send", arguments: ["pane_id": id, "text": "printf test", "submit": true])
        for arguments: [String: Any] in [
            ["pane_id": "Terminal", "text": "test"], ["pane_id": id, "text": "test", "submit": 1],
            ["pane_id": id, "text": "test", "other": true], ["text": "test"], ["pane_id": id, "text": NSNull()]
        ] { XCTAssertThrowsError(try ControlTools.validate("mimpli_terminal_send", arguments: arguments)) }
        for value: Any in [true, 0, 501, 1.5, "10"] {
            XCTAssertThrowsError(try ControlTools.validate("mimpli_terminal_read", arguments: ["pane_id": id, "lines": value]))
        }
        XCTAssertThrowsError(try ControlTools.validate("unknown", arguments: [:]))
        try ControlTools.validate("mimpli_view", arguments: ["view": "kanban"])
        try ControlTools.validate("mimpli_kanban_create", arguments: [
            "title": "Build Kanban",
            "status": "todo",
            "project_id": id,
            "job_id": "d8695b62268f4a26a7fbc04a8dcc56a6",
            "pr_urls": ["https://github.com/agentdouble/termia/pull/42"],
            "needs_attention": false,
        ])
        try ControlTools.validate("mimpli_kanban_update", arguments: [
            "id": id,
            "status": "review",
            "progress": "PR #42",
            "pr_url": "https://github.com/agentdouble/termia/pull/42",
            "job_id": "abc123",
        ])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_update", arguments: ["id": "not-uuid", "status": "done"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_update", arguments: ["id": id, "status": "invalid"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_create", arguments: ["title": "Bad PRs", "pr_urls": [42]]))
    }

    func testKanbanRequestSchemaValidation() throws {
        XCTAssertEqual(ControlTools.definitions.count, 20)

        let createTool = try XCTUnwrap(ControlTools.definitions.first { ($0["name"] as? String) == "mimpli_kanban_create" })
        let createSchema = try XCTUnwrap(createTool["inputSchema"] as? [String: Any])
        let createProperties = try XCTUnwrap(createSchema["properties"] as? [String: [String: Any]])
        let createRequired = try XCTUnwrap(createSchema["required"] as? [String])
        XCTAssertEqual(createProperties["request"]?["type"] as? String, "string")
        XCTAssertEqual(createProperties["title"]?["type"] as? String, "string")
        XCTAssertEqual(createProperties["description"]?["type"] as? String, "string")
        XCTAssertTrue(createRequired.isEmpty)

        let updateTool = try XCTUnwrap(ControlTools.definitions.first { ($0["name"] as? String) == "mimpli_kanban_update" })
        let updateSchema = try XCTUnwrap(updateTool["inputSchema"] as? [String: Any])
        let updateProperties = try XCTUnwrap(updateSchema["properties"] as? [String: [String: Any]])
        let updateRequired = try XCTUnwrap(updateSchema["required"] as? [String])
        XCTAssertEqual(updateProperties["request"]?["type"] as? String, "string")
        XCTAssertEqual(updateRequired, ["id"])

        let id = UUID().uuidString
        try ControlTools.validate("mimpli_kanban_create", arguments: ["request": "Single task text\nSecond line"])
        try ControlTools.validate("mimpli_kanban_create", arguments: [:])
        try ControlTools.validate("mimpli_kanban_update", arguments: ["id": id, "request": "Updated task text"])

        for badRequest: Any in [42, true, ["line"], NSNull()] {
            XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_create", arguments: ["request": badRequest]))
            XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_update", arguments: ["id": id, "request": badRequest]))
        }
    }

    func testMCPDiscoveryAndFailuresWorkWithoutTheApp() throws {
        let handshake = ControlMCP.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], configuration: "/missing")
        XCTAssertEqual((handshake?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNil(ControlMCP.handle(["method": "notifications/initialized"], configuration: "/missing"))
        let list = ControlMCP.handle(["id": 2, "method": "tools/list"], configuration: "/missing")
        XCTAssertEqual(((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.count, 20)
        let failed = ControlMCP.handle(["id": 3, "method": "tools/call", "params": ["name": "mimpli_state"]], configuration: "/missing")
        XCTAssertEqual((failed?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertNil(failed?["error"], "Tool failures belong in the tool result")
    }

    @MainActor func testSocketAuthenticatesAndRunsOperationsOnMainActor() async throws {
        var calls = 0
        let service = try ControlService { tool, _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(tool, "mimpli_state")
            calls += 1
            return ["calls": calls]
        }
        defer { service.stop() }
        let access = service.access
        let result = try await Task.detached { try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]) }.value
        XCTAssertEqual(result["calls"] as? Int, 1)
        let forged = ControlAccess(socket: access.socket, token: "wrong")
        let denied = await Task.detached { Result { try ControlClient.call(access: forged, tool: "mimpli_state", arguments: [:]) } }.value
        XCTAssertThrowsError(try denied.get())
        XCTAssertEqual(calls, 1, "Unauthorized input never reaches the app")
        let attributes = try FileManager.default.attributesOfItem(atPath: access.socket)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        service.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.socket))
        XCTAssertThrowsError(try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]))
        XCTAssertNotEqual(ControlAccess.configuration(dev: true), ControlAccess.configuration(dev: false))
    }

}
