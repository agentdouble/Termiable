import AppKit
import XCTest
import MimpliControlCore
@testable import ChatableModule
@testable import SpacesModule
@testable import Termia

final class CTOStrategyControlTests: XCTestCase {
    private var root: URL!
    private var suite = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cto-strategy-control-\(UUID().uuidString)", isDirectory: true)
        for folder in ["vault/Projects", "Projects/alpha", "Projects/beta"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        suite = "Termiable.CTOStrategyControlTests.\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor private func makeController() throws -> WorkspaceController {
        _ = NSApplication.shared
        let settings = TermiaSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        try settings.setProjectsRoot(root.appendingPathComponent("Projects").path)
        let controller = WorkspaceController(settings: settings, store: WorkspaceStore(url: root.appendingPathComponent("data/workspace.json")))
        _ = controller.view
        controller.loadProjects()
        return controller
    }

    @MainActor func testMemoryToolsReadAndUpdateAnEnabledProject() async throws {
        let controller = try makeController()
        XCTAssertNil(controller.ctoStrategyMemory, "A controller never reaches the real vault by default")
        let alpha = try await controller.performControl("mimpli_cto_project_add", arguments: ["path": root.appendingPathComponent("Projects/alpha").path])
        let beta = try await controller.performControl("mimpli_cto_project_add", arguments: ["path": root.appendingPathComponent("Projects/beta").path, "enabled": false])
        let tabID = try XCTUnwrap(alpha["tab_id"] as? String)
        let alphaID = try XCTUnwrap(alpha["target_id"] as? String), betaID = try XCTUnwrap(beta["target_id"] as? String)

        do {
            _ = try await controller.performControl("mimpli_cto_memory_read", arguments: ["tab_id": tabID, "target_id": alphaID])
            XCTFail("No vault")
        } catch { XCTAssertEqual(error as? CTOStrategyError, .memoryUnavailable) }

        let memory = CTOStrategyMemory(root: root.appendingPathComponent("vault"))
        controller.ctoStrategyMemory = memory
        let view = try controller.resolveRemoteCTOTab(args: [:]).1
        XCTAssertEqual(view.ctoStrategyIndex(), CTOStrategyIndex(entries: []))

        let empty = try await controller.performControl("mimpli_cto_memory_read", arguments: ["tab_id": tabID, "target_id": alphaID])
        XCTAssertEqual(empty["exists"] as? Bool, false)
        let added = try await controller.performControl("mimpli_cto_memory_update", arguments: [
            "tab_id": tabID, "target_id": alphaID, "section": "roadmap", "content": "Sortir la version 2",
        ])
        XCTAssertEqual(added["changed"] as? Bool, true)
        XCTAssertEqual(added["sync"] as? String, "unavailable")
        XCTAssertEqual(added["path"] as? String, root.appendingPathComponent("vault/Projects/alpha/Strategie CTO - alpha.md").path)

        let replaced = try await controller.performControl("mimpli_cto_memory_update", arguments: [
            "tab_id": tabID, "target_id": alphaID, "section": "roadmap", "content": "1. Version 3",
            "mode": "replace", "revision": try XCTUnwrap(added["revision"] as? String),
        ])
        XCTAssertEqual(replaced["changed"] as? Bool, true)
        // A single enabled project does not need to be named.
        let read = try await controller.performControl("mimpli_cto_memory_read", arguments: ["tab_id": tabID, "section": "roadmap"])
        XCTAssertEqual(read["target_id"] as? String, alphaID)
        XCTAssertEqual((read["sections"] as? [String: [String: Any]])?["roadmap"]?["content"] as? String, "1. Version 3")
        XCTAssertEqual(view.ctoStrategyIndex()?.entries.map(\.label), ["alpha"])

        do {
            _ = try await controller.performControl("mimpli_cto_memory_update", arguments: [
                "tab_id": tabID, "target_id": betaID, "section": "debt", "content": "x",
            ])
            XCTFail("A disabled project is out of scope")
        } catch { XCTAssertEqual(error as? CTOWorkerError, .targetNotFound(try XCTUnwrap(UUID(uuidString: betaID)))) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("vault/Projects").path), ["alpha"])
    }

    func testToolArgumentsAreValidated() {
        XCTAssertNoThrow(try ControlTools.validate("mimpli_cto_memory_update", arguments: ["tab_id": UUID().uuidString, "section": "debt", "content": "x"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_memory_update", arguments: ["tab_id": UUID().uuidString, "section": "autre", "content": "x"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_memory_update", arguments: ["tab_id": UUID().uuidString, "section": "debt"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_memory_read", arguments: ["tab_id": "x"]))
    }
}
