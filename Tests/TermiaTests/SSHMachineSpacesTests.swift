import AppKit
import XCTest
import MimpliControlCore
@testable import Termia

final class SSHMachineSpacesTests: XCTestCase {
    func testSSHSpacesPersistAndLegacySpacesDecodeAsLocal() throws {
        let radis = SSHConnection(name: "radis", host: "radis")
        let localSpace = try WorkspaceSpace(name: "En cours")
        let remoteActive = try WorkspaceSpace(name: "En cours", connectionID: radis.id)
        let remoteWaiting = try WorkspaceSpace(name: "En attente", connectionID: radis.id)
        let remoteProject = WorkspaceProject(path: "/Users/radis/Projects/demo", spaceID: remoteActive.id, connectionID: radis.id)
        var document = WorkspaceDocument()
        document.connections = [radis]
        document.spaces = [localSpace, remoteActive, remoteWaiting]
        document.projects = [remoteProject]

        let restored = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        XCTAssertNil(restored.space(withID: localSpace.id)?.connectionID)
        XCTAssertEqual(restored.space(withID: remoteActive.id)?.connectionID, radis.id)
        XCTAssertEqual(restored.space(withID: remoteWaiting.id)?.connectionID, radis.id)
        XCTAssertEqual(restored.projects.first?.spaceID, remoteActive.id)
        XCTAssertEqual(restored.projects.first?.connectionID, radis.id)

        let legacyJSON = """
        {"projects":[],"spaces":[{"id":"\(UUID())","name":"Legacy"}]}
        """
        let legacy = try JSONDecoder().decode(WorkspaceDocument.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.spaces.first?.name, "Legacy")
        XCTAssertNil(legacy.spaces.first?.connectionID)
    }

    func testSidebarGroupsSpacesUnderSSHMachineAndCollapsesMachineCleanly() throws {
        _ = NSApplication.shared
        let radis = SSHConnection(name: "radis", host: "radis")
        let localSpace = try WorkspaceSpace(name: "En cours")
        let radisActive = try WorkspaceSpace(name: "En cours", connectionID: radis.id)
        let radisWaiting = try WorkspaceSpace(name: "En attente", connectionID: radis.id)

        let localProject = WorkspaceProject(path: "/tmp/local", spaceID: localSpace.id)
        localProject.sessions = [SessionRecord(title: "Local terminal")]

        let remoteInSpace = WorkspaceProject(path: "/Users/radis/Projects/a", spaceID: radisActive.id, connectionID: radis.id)
        let remoteInSpaceSession = SessionRecord(title: "Remote A")
        remoteInSpaceSession.connectionID = radis.id
        remoteInSpace.sessions = [remoteInSpaceSession]

        let remoteDirect = WorkspaceProject(path: "/Users/radis/Projects/direct", connectionID: radis.id)
        let remoteDirectSession = SessionRecord(title: "Remote Direct")
        remoteDirectSession.connectionID = radis.id
        remoteDirect.sessions = [remoteDirectSession]

        var document = WorkspaceDocument()
        document.connections = [radis]
        document.spaces = [localSpace, radisActive, radisWaiting]
        document.projects = [localProject, remoteInSpace, remoteDirect]

        let saved = try JSONEncoder().encode(document)
        let sidebar = ProjectSidebar()
        sidebar.update(document)

        let machineNode = try XCTUnwrap(sidebar.machineNode(for: radis.id))
        XCTAssertTrue(sidebar.outline.parent(forItem: localSpace) == nil)
        XCTAssertTrue(sidebar.outline.parent(forItem: machineNode) == nil)
        XCTAssertTrue(sidebar.outline.parent(forItem: radisActive) as? WorkspaceMachine === machineNode)
        XCTAssertTrue(sidebar.outline.parent(forItem: radisWaiting) as? WorkspaceMachine === machineNode)
        XCTAssertTrue(sidebar.outline.parent(forItem: remoteDirect) as? WorkspaceMachine === machineNode)
        XCTAssertTrue(sidebar.outline.parent(forItem: remoteInSpace) as? WorkspaceSpace === radisActive)

        XCTAssertTrue(sidebar.outline.isItemExpanded(machineNode))
        XCTAssertTrue(sidebar.outline.isItemExpanded(radisActive))
        XCTAssertEqual(sidebar.visibleSessionIDs, Set([localProject.sessions[0].id, remoteInSpaceSession.id, remoteDirectSession.id]))

        // Collapsing the SSH machine via its menu action folds its spaces and projects, keeping local items open.
        let toggle = NSMenuItem(title: "Collapse Machine", action: #selector(ProjectSidebar.toggleMachineDisclosure(_:)), keyEquivalent: "")
        toggle.representedObject = machineNode
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: sidebar, from: toggle))

        XCTAssertFalse(sidebar.outline.isItemExpanded(machineNode))
        XCTAssertFalse(sidebar.outline.isItemExpanded(radisActive))
        XCTAssertFalse(sidebar.outline.isItemExpanded(remoteInSpace))
        XCTAssertFalse(sidebar.outline.isItemExpanded(remoteDirect))
        XCTAssertTrue(sidebar.outline.isItemExpanded(localSpace))
        XCTAssertEqual(sidebar.visibleSessionIDs, Set([localProject.sessions[0].id]))

        // Re-updating the sidebar preserves the collapsed state of the SSH machine.
        sidebar.update(document, selecting: localSpace)
        XCTAssertFalse(sidebar.outline.isItemExpanded(machineNode))
        XCTAssertEqual(sidebar.visibleSessionIDs, Set([localProject.sessions[0].id]))

        // Re-expanding the SSH machine via menu action shows its spaces folded.
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: sidebar, from: toggle))
        XCTAssertTrue(sidebar.outline.isItemExpanded(machineNode))
        XCTAssertFalse(sidebar.outline.isItemExpanded(radisActive))
        XCTAssertFalse(sidebar.outline.isItemExpanded(remoteDirect))

        // Selecting a session inside a collapsed machine expands the full ancestor chain.
        sidebar.outline.collapseItem(machineNode)
        XCTAssertFalse(sidebar.outline.isItemExpanded(machineNode))
        sidebar.select(remoteInSpaceSession, expanding: remoteInSpace)
        XCTAssertTrue(sidebar.outline.isItemExpanded(machineNode))
        XCTAssertTrue(sidebar.outline.isItemExpanded(radisActive))
        XCTAssertTrue(sidebar.outline.isItemExpanded(remoteInSpace))
        XCTAssertTrue(sidebar.selection as? SessionRecord === remoteInSpaceSession)

        // Folding never modifies saved workspace data.
        let before = try JSONSerialization.jsonObject(with: saved) as? NSDictionary
        let after = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? NSDictionary
        XCTAssertEqual(before, after)
    }

    func testWorkspaceMoveOrganizesSpacesAndProjectsWithinAndAcrossMachinesSafely() throws {
        let radis = SSHConnection(name: "radis", host: "radis")
        let codein = SSHConnection(name: "codein", host: "codein")
        let localSpace = try WorkspaceSpace(name: "Local")
        let radisA = try WorkspaceSpace(name: "En cours", connectionID: radis.id)
        let radisB = try WorkspaceSpace(name: "En attente", connectionID: radis.id)
        let emptySpace = try WorkspaceSpace(name: "Empty")

        let localProject = WorkspaceProject(path: "/tmp/local", spaceID: localSpace.id)
        let radisProject = WorkspaceProject(path: "/Users/radis/Projects/app", spaceID: radisA.id, connectionID: radis.id)
        let codeinProject = WorkspaceProject(path: "/home/safran/codein", connectionID: codein.id)

        var document = WorkspaceDocument()
        document.connections = [radis, codein]
        document.spaces = [localSpace, emptySpace, radisA, radisB]
        document.projects = [localProject, radisProject, codeinProject]

        // Move radis project between radis spaces and directly under radis machine.
        let moveToB = WorkspaceDrop(item: WorkspaceDragItem(radisProject)!, destination: .space(radisB.id), childIndex: -1)
        _ = try WorkspaceMove.apply(moveToB, to: &document)
        XCTAssertEqual(radisProject.spaceID, radisB.id)

        let moveToMachine = WorkspaceDrop(item: WorkspaceDragItem(radisProject)!, destination: .machine(radis.id), childIndex: -1)
        let undoMachine = try WorkspaceMove.apply(moveToMachine, to: &document)
        XCTAssertNil(radisProject.spaceID)
        XCTAssertTrue(WorkspaceMove.children(in: .machine(radis.id), of: document).contains { $0 === radisProject })
        undoMachine.apply(to: &document)
        XCTAssertEqual(radisProject.spaceID, radisB.id)

        // Reorder spaces inside radis without changing connectionID.
        let reorder = WorkspaceDrop(item: WorkspaceDragItem(radisB)!, destination: .machine(radis.id), childIndex: 0)
        _ = try WorkspaceMove.apply(reorder, to: &document)
        let radisSpaces = document.spaces.filter { $0.connectionID == radis.id }
        XCTAssertEqual(radisSpaces.map(\.id), [radisB.id, radisA.id])

        // Empty space can move into an SSH machine and rollback cleanly.
        let moveEmpty = WorkspaceDrop(item: WorkspaceDragItem(emptySpace)!, destination: .machine(radis.id), childIndex: -1)
        let undoEmpty = try WorkspaceMove.apply(moveEmpty, to: &document)
        XCTAssertEqual(emptySpace.connectionID, radis.id)
        undoEmpty.apply(to: &document)
        XCTAssertNil(emptySpace.connectionID)

        // Cross-machine invalid moves are rejected.
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(localProject)!, destination: .space(radisA.id), childIndex: -1), to: document))
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(localProject)!, destination: .machine(radis.id), childIndex: -1), to: document))
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(radisProject)!, destination: .root, childIndex: -1), to: document))
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(radisProject)!, destination: .machine(codein.id), childIndex: -1), to: document))
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(radisB)!, destination: .root, childIndex: -1), to: document))
        XCTAssertFalse(WorkspaceMove.canApply(WorkspaceDrop(item: WorkspaceDragItem(radisB)!, destination: .machine(codein.id), childIndex: -1), to: document))
    }

    func testSessionIndexOrdersLocalBeforeSSHMachinesAndSpaces() throws {
        let radis = SSHConnection(name: "radis", host: "radis")
        let localSpace = try WorkspaceSpace(name: "Local")
        let radisSpace = try WorkspaceSpace(name: "Radis En cours", connectionID: radis.id)

        let localProject = WorkspaceProject(path: "/tmp/local", spaceID: localSpace.id)
        let sLocal = SessionRecord(title: "Local")
        localProject.sessions = [sLocal]

        let radisSpaced = WorkspaceProject(path: "/Users/radis/a", spaceID: radisSpace.id, connectionID: radis.id)
        let sRadisSpaced = SessionRecord(title: "Radis Spaced")
        radisSpaced.sessions = [sRadisSpaced]

        let radisDirect = WorkspaceProject(path: "/Users/radis/b", connectionID: radis.id)
        let sRadisDirect = SessionRecord(title: "Radis Direct")
        radisDirect.sessions = [sRadisDirect]

        let index = WorkspaceSessionIndex(projects: [radisDirect, radisSpaced, localProject],
                                          sessions: [],
                                          spaces: [radisSpace, localSpace],
                                          connections: [radis])
        XCTAssertEqual(index[sLocal.id]?.order, 0)
        XCTAssertEqual(index[sRadisSpaced.id]?.order, 1)
        XCTAssertEqual(index[sRadisDirect.id]?.order, 2)
    }

    @MainActor func testControlAndComposerFlowsSupportSSHSpacesAndMachineDisclosure() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.SSHSpaces.\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let radis = SSHConnection(name: "radis", host: "radis", projectsRoot: "~/Projects")
        let existingRemote = WorkspaceProject(path: "/Users/radis/Projects/existing", connectionID: radis.id)
        var initial = WorkspaceDocument()
        initial.connections = [radis]
        initial.projects = [existingRemote]
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(initial)

        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view
        controller.loadProjects()
        defer { controller.stopAll() }

        // Create SSH space via Control API.
        let created = try await controller.performControl("mimpli_space_create", arguments: [
            "name": "En cours",
            "connection_id": radis.id.uuidString,
        ])
        let spaceID = try XCTUnwrap(created["id"] as? String)
        XCTAssertEqual(created["connection_id"] as? String, radis.id.uuidString)

        // Move remote project into the SSH space via Control API, then back to the machine root.
        _ = try await controller.performControl("mimpli_move", arguments: [
            "kind": "project",
            "id": existingRemote.id.uuidString,
            "destination_kind": "space",
            "destination_id": spaceID,
        ])
        XCTAssertEqual(controller.document.projects.first?.spaceID?.uuidString, spaceID)

        // Collapse and expand the SSH machine via Control API.
        let collapsed = try await controller.performControl("mimpli_disclosure", arguments: [
            "kind": "machine",
            "id": radis.id.uuidString,
            "expanded": false,
        ])
        XCTAssertEqual(collapsed["expanded"] as? Bool, false)

        let snapshotCollapsed = controller.controlSnapshot()
        let connections = try XCTUnwrap(snapshotCollapsed["connections"] as? [[String: Any]])
        XCTAssertEqual(connections.first?["expanded"] as? Bool, false)

        let expanded = try await controller.performControl("mimpli_disclosure", arguments: [
            "kind": "machine",
            "id": radis.id.uuidString,
            "expanded": true,
        ])
        XCTAssertEqual(expanded["expanded"] as? Bool, true)

        // Selecting the SSH machine via Control API reports kind=machine.
        let selected = try await controller.performControl("mimpli_select", arguments: [
            "kind": "machine",
            "id": radis.id.uuidString,
        ])
        let selection = try XCTUnwrap(selected["selection"] as? [String: Any])
        XCTAssertEqual(selection["kind"] as? String, "machine")
        XCTAssertEqual(selection["id"] as? String, radis.id.uuidString)

        // Opening New Project / Existing Folder inside an SSH space targets that SSH machine.
        let remoteSpace = try XCTUnwrap(controller.document.space(withID: UUID(uuidString: spaceID)))
        controller.addProject(in: remoteSpace)
        XCTAssertEqual(controller.composerConnection?.id, radis.id)
        controller.cancelComposer()

        controller.attachProject(in: remoteSpace)
        XCTAssertEqual(controller.composerConnection?.id, radis.id)
        controller.cancelComposer()

        // Removing the SSH space keeps its remote project under the SSH machine.
        controller.removeSpace(remoteSpace)
        XCTAssertTrue(controller.document.spaces.isEmpty)
        let remainingProject = try XCTUnwrap(controller.document.projects.first)
        XCTAssertNil(remainingProject.spaceID)
        XCTAssertEqual(remainingProject.connectionID, radis.id)
        let machineNode = try XCTUnwrap(controller.sidebar.machineNode(for: radis.id))
        XCTAssertTrue(controller.sidebar.outline.parent(forItem: remainingProject) as? WorkspaceMachine === machineNode)

        // Creating a space through the UI flow targeting radis persists connectionID.
        controller.newSpace(on: radis)
        XCTAssertEqual(controller.composerConnection?.id, radis.id)
        controller.createSpace(named: "En attente")
        let uiSpace = try XCTUnwrap(controller.document.spaces.first)
        XCTAssertEqual(uiSpace.name, "En attente")
        XCTAssertEqual(uiSpace.connectionID, radis.id)
    }
}
