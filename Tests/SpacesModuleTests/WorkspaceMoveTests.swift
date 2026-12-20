import Foundation
import XCTest
@testable import SpacesModule
import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel

final class WorkspaceMoveTests: XCTestCase {
    func testMovingAProjectSessionKeepsTheSameTerminalAndOriginalWorkingFolder() throws {
        let first = WorkspaceProject(path: "/tmp/first")
        let second = WorkspaceProject(path: "/tmp/second")
        let record = SessionRecord(title: "Active terminal")
        first.sessions = [record]
        var document = WorkspaceDocument()
        document.projects = [first, second]
        let run = WorkspaceSession(record: record, project: first, appearance: TerminalAppearance())
        let pane = try XCTUnwrap(run.focusedPane)
        pane.terminal.view.terminal.feed("Existing output".utf8)
        let layout = run.layout

        let undo = try WorkspaceMove.apply(drop(record, into: .project(second.id)), to: &document)
        run.move(to: second)
        XCTAssertTrue(first.sessions.isEmpty)
        XCTAssertTrue(second.sessions.first === record)
        XCTAssertTrue(run.focusedPane === pane)
        XCTAssertTrue(run.layout === layout)
        XCTAssertEqual(run.workingDirectory, "/tmp/first")
        XCTAssertEqual(pane.terminal.view.terminal.line(at: 0).prefix(15).map(\.text).joined(), "Existing output")

        let restored = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        let saved = try XCTUnwrap(restored.projects[1].sessions.first)
        XCTAssertEqual(saved.id, record.id)
        XCTAssertEqual(saved.workingDirectory(in: restored.projects[1]), "/tmp/first")

        undo.apply(to: &document)
        XCTAssertTrue(first.sessions.first === record)
        XCTAssertTrue(second.sessions.isEmpty)
        XCTAssertNil(record.directory)
    }

    func testTerminalCanMoveBetweenRootSpaceAndProjectWithoutChangingItsFolder() throws {
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/project", spaceID: space.id)
        let record = SessionRecord(title: "Terminal")
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        document.sessions = [record]

        _ = try WorkspaceMove.apply(drop(record, into: .space(space.id)), to: &document)
        XCTAssertEqual(record.spaceID, space.id)
        XCTAssertTrue(WorkspaceMove.children(in: .space(space.id), of: document).last === record)
        XCTAssertFalse(WorkspaceMove.children(in: .root, of: document).contains { $0 === record })
        let saved = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        XCTAssertEqual(saved.sessions.first?.spaceID, space.id)

        _ = try WorkspaceMove.apply(drop(record, into: .project(project.id)), to: &document)
        XCTAssertTrue(document.sessions.isEmpty)
        XCTAssertTrue(project.sessions.first === record)
        XCTAssertNil(record.spaceID)
        XCTAssertEqual(record.workingDirectory(in: project), NSHomeDirectory())

        _ = try WorkspaceMove.apply(drop(record, into: .root), to: &document)
        XCTAssertTrue(project.sessions.isEmpty)
        XCTAssertTrue(document.sessions.first === record)
        XCTAssertNil(record.spaceID)
        XCTAssertEqual(record.workingDirectory(in: nil), NSHomeDirectory())
    }

    func testWorktreeSessionRetainsItsIsolatedCopyAcrossMoves() throws {
        let first = WorkspaceProject(path: "/tmp/source")
        let second = WorkspaceProject(path: "/tmp/other")
        let workspace = IsolatedWorkspace(path: "/tmp/copy/subfolder", rootPath: "/tmp/copy",
                                          branch: "termish/test", baseCommit: "abc123")
        let record = SessionRecord(title: "Isolated", workspace: workspace)
        first.sessions = [record]
        var document = WorkspaceDocument()
        document.projects = [first, second]
        _ = try WorkspaceMove.apply(drop(record, into: .project(second.id)), to: &document)
        XCTAssertEqual(record.workspace, workspace)
        XCTAssertEqual(record.workingDirectory(in: second), workspace.path)
        _ = try WorkspaceMove.apply(drop(record, into: .root), to: &document)
        XCTAssertEqual(record.workspace, workspace)
        XCTAssertEqual(record.workingDirectory(in: nil), workspace.path)
    }

    func testReorderingAdjustsForTheRemovedRowAndCanBeRolledBack() throws {
        let space = try WorkspaceSpace(name: "Team")
        let first = WorkspaceProject(path: "/tmp/first", spaceID: space.id)
        let second = WorkspaceProject(path: "/tmp/second", spaceID: space.id)
        let a = SessionRecord(title: "A")
        let b = SessionRecord(title: "B")
        let c = SessionRecord(title: "C")
        first.sessions = [a, b, c]
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [first, second]
        let undo = try WorkspaceMove.apply(drop(a, into: .project(first.id), at: 2), to: &document)
        XCTAssertEqual(first.sessions.map(\.id), [b.id, a.id, c.id])
        undo.apply(to: &document)
        XCTAssertEqual(first.sessions.map(\.id), [a.id, b.id, c.id])
        _ = try WorkspaceMove.apply(drop(first, into: .space(space.id), at: 2), to: &document)
        XCTAssertEqual(document.projects.map(\.id), [second.id, first.id])
        _ = try WorkspaceMove.apply(drop(first, into: .root), to: &document)
        XCTAssertNil(first.spaceID)
        XCTAssertEqual(first.path, "/tmp/first")
        XCTAssertEqual(first.sessions.map(\.id), [a.id, b.id, c.id])
    }

    func testSpaceOrderAndAgentOrderFollowTheVisibleHierarchy() throws {
        let a = try WorkspaceSpace(name: "A")
        let b = try WorkspaceSpace(name: "B")
        let project = WorkspaceProject(path: "/tmp/project", spaceID: b.id)
        let inProject = SessionRecord(title: "Project")
        project.sessions = [inProject]
        let inA = SessionRecord(title: "Space")
        inA.spaceID = a.id
        let atRoot = SessionRecord(title: "Root")
        var document = WorkspaceDocument()
        document.spaces = [a, b]
        document.projects = [project]
        document.sessions = [atRoot, inA]
        _ = try WorkspaceMove.apply(drop(b, into: .root, at: 0), to: &document)
        XCTAssertEqual(document.spaces.map(\.id), [b.id, a.id])
        let index = WorkspaceSessionIndex(projects: document.projects, sessions: document.sessions, spaces: document.spaces)
        XCTAssertEqual(index[inProject.id]?.order, 0)
        XCTAssertEqual(index[inA.id]?.order, 1)
        XCTAssertEqual(index[atRoot.id]?.order, 2)
    }

    func testInvalidNestingDoesNotModifyTheDocument() throws {
        let space = try WorkspaceSpace(name: "Team")
        let project = WorkspaceProject(path: "/tmp/project")
        var document = WorkspaceDocument()
        document.spaces = [space]
        document.projects = [project]
        let before = try JSONEncoder().encode(document)
        XCTAssertThrowsError(try WorkspaceMove.apply(drop(space, into: .space(space.id)), to: &document))
        XCTAssertThrowsError(try WorkspaceMove.apply(drop(project, into: .project(project.id)), to: &document))
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceDocument.self, from: before).projects.first?.id, document.projects.first?.id)
        XCTAssertNil(project.spaceID)
        XCTAssertTrue(project.sessions.isEmpty)
    }

    private func drop(_ item: AnyObject, into container: WorkspaceContainer, at index: Int = -1) -> WorkspaceDrop {
        WorkspaceDrop(item: WorkspaceDragItem(item)!, destination: container, childIndex: index)
    }
}
