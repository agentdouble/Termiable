import XCTest
@testable import MimpliControlCore

final class ControlCLITests: XCTestCase {
    private let space = UUID().uuidString
    private let project = UUID().uuidString
    private let session = UUID().uuidString
    private let pane = UUID().uuidString

    private var state: [String: Any] {
        ["app": "Mimpli Dev", "channel": "dev", "spaces": [["id": space, "name": "Work"]],
         "projects": [["id": project, "name": "Project", "path": "/tmp/project", "space_id": space,
                       "sessions": [["id": session, "name": "Terminal", "open": true, "selected_tab_id": pane,
                                     "tabs": (0..<20).map { index in
                                         ["id": pane, "name": "Terminal \(index)",
                                          "panes": [["id": pane, "directory": "/tmp/project", "running": true, "state": "running"]]] as [String: Any]
                                     }]]]]]
    }

    func testDefaultStateKeepsRoutingIDsWithoutDumpingLayouts() throws {
        let snapshot = state
        let result = try ControlCLI.evaluate(["state"]) { tool, _ in
            XCTAssertEqual(tool, "mimpli_state"); return snapshot
        }
        let projects = try XCTUnwrap(result["projects"] as? [[String: Any]])
        XCTAssertEqual(projects[0]["id"] as? String, project)
        XCTAssertEqual(projects[0]["session_count"] as? Int, 1)
        XCTAssertNil(projects[0]["sessions"])
        XCTAssertEqual(result["session_count"] as? Int, 1)
        XCTAssertLessThan(try ControlJSON.encode(result).count, try ControlJSON.encode(snapshot).count / 4)
        let full = try ControlCLI.evaluate(["state", "--full"]) { _, _ in snapshot }
        XCTAssertEqual(try ControlJSON.string(full), try ControlJSON.string(snapshot))
    }

    func testFocusedQueriesUseRealUUIDsAndPreservePaneTargets() throws {
        let snapshot = state
        let projects = try ControlCLI.evaluate(["state", "projects", space.lowercased()]) { _, _ in snapshot }
        XCTAssertEqual((projects["projects"] as? [[String: Any]])?.count, 1)
        let sessions = try ControlCLI.evaluate(["state", "sessions", project]) { _, _ in snapshot }
        XCTAssertEqual((sessions["sessions"] as? [[String: Any]])?.first?["project_id"] as? String, project)
        let panes = try ControlCLI.evaluate(["state", "panes", session]) { _, _ in snapshot }
        XCTAssertEqual((panes["panes"] as? [[String: Any]])?.first?["id"] as? String, pane)
        XCTAssertEqual((panes["panes"] as? [[String: Any]])?.first?["tab_id"] as? String, pane)
        XCTAssertThrowsError(try ControlCLI.evaluate(["state", "sessions", UUID().uuidString]) { _, _ in snapshot })
        XCTAssertThrowsError(try ControlCLI.evaluate(["state", "panes"]) { _, _ in XCTFail("No query for malformed input"); return [:] })
        XCTAssertThrowsError(try ControlCLI.evaluate(["state", "panes", "Terminal"]) { _, _ in XCTFail("No query for display names"); return [:] })
    }

    func testDiscoveryLoadsOnlyOneSchemaAndCallsAcceptShortActionNames() throws {
        let names = try ControlCLI.evaluate(["tools"]) { _, _ in XCTFail("Discovery does not contact the app"); return [:] }
        XCTAssertEqual((names["tools"] as? [String])?.count, 43)
        XCTAssertTrue((names["tools"] as? [String])?.contains("chatable_open") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_state") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_send") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_stop") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_tts") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_list") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_search") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_create") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_add") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_toggle") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_set_enabled") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_archive") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_project_remove") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_worker_spawn") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_worker_send") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_memory_read") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_memory_update") == true)
        for action in ["status", "create", "list", "read", "update"] {
            XCTAssertTrue((names["tools"] as? [String])?.contains("cto_kanban_\(action)") == true)
        }
        XCTAssertTrue((names["tools"] as? [String])?.contains("cto_peekaboo") == true)
        XCTAssertTrue((names["tools"] as? [String])?.contains("tab_move") == true)
        XCTAssertFalse((names["tools"] as? [String])?.contains("kanban_update") == true)
        let one = try ControlCLI.evaluate(["tools", "space_create"]) { _, _ in XCTFail(); return [:] }
        XCTAssertEqual(one["name"] as? String, "mimpli_space_create")
        XCTAssertNil(one["tools"])
        let result = try ControlCLI.evaluate(["call", "space_create", #"{"name":"Demo"}"#]) { tool, args in
            XCTAssertEqual(tool, "mimpli_space_create"); XCTAssertEqual(args["name"] as? String, "Demo")
            return ["id": self.space]
        }
        XCTAssertEqual(result["id"] as? String, space)
        XCTAssertThrowsError(try ControlCLI.evaluate(["call", "mimpli_terminal_send", #"{"pane_id":"Terminal","text":"test"}"#]) { _, _ in XCTFail(); return [:] })
    }

    func testRemovedKanbanStateQueryIsRejected() {
        XCTAssertThrowsError(try ControlCLI.evaluate(["state", "kanban"]) { _, _ in XCTFail(); return [:] })
    }
}
