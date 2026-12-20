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

final class WorkspaceDocumentTests: XCTestCase {
    func testRenamedProjectAndSpaceKeepTheirPathsIDsAndSessionsAfterReload() throws {
        let space = try WorkspaceSpace(name: "Original space")
        let project = WorkspaceProject(path: "/tmp/original-folder", spaceID: space.id)
        let session = SessionRecord(title: "Running terminal")
        project.sessions.append(session)
        project.displayName = try WorkspaceName.validated("  Projet renommé  ")
        space.name = try WorkspaceName.validated("  Équipe principale  ")
        var document = WorkspaceDocument()
        document.projects = [project]
        document.spaces = [space]

        let restored = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        let saved = try XCTUnwrap(restored.projects.first)
        XCTAssertEqual(saved.id, project.id)
        XCTAssertEqual(saved.name, "Projet renommé")
        XCTAssertEqual(saved.path, "/tmp/original-folder")
        XCTAssertEqual(saved.sessions.first?.id, session.id)
        XCTAssertEqual(saved.spaceID, space.id)
        XCTAssertEqual(restored.spaces.first?.id, space.id)
        XCTAssertEqual(restored.spaces.first?.name, "Équipe principale")
        XCTAssertEqual(saved.sessions.first?.workingDirectory(in: saved), "/tmp/original-folder")
    }

    func testWorkspaceNamesRejectEmptyAndControlCharacters() throws {
        XCTAssertEqual(try WorkspaceName.validated("  Équipe / R&D  "), "Équipe / R&D")
        for invalid in ["", "   ", "bad\nname", "bad\u{7}name", "bad\u{7f}name"] {
            XCTAssertThrowsError(try WorkspaceName.validated(invalid))
        }
    }

    func testStandaloneTerminalsPersistWithoutAProjectAndRemainAvailableToAgents() throws {
        let project = WorkspaceProject(path: "/tmp/project")
        project.sessions.append(SessionRecord(title: "Project terminal"))
        let terminal = SessionRecord(title: "Terminal")
        terminal.conversationTitle = "Independent conversation"
        var document = WorkspaceDocument()
        document.projects = [project]
        document.sessions = [terminal]

        let restored = try JSONDecoder().decode(WorkspaceDocument.self, from: JSONEncoder().encode(document))
        let record = try XCTUnwrap(restored.sessions.first)
        XCTAssertEqual(record.id, terminal.id)
        XCTAssertEqual(record.displayTitle, "Independent conversation")
        XCTAssertEqual(record.workingDirectory(in: nil), NSHomeDirectory())
        XCTAssertEqual(restored.projects.first?.sessions.first?.title, "Project terminal")

        let index = WorkspaceSessionIndex(projects: restored.projects, sessions: restored.sessions)
        let location = try XCTUnwrap(index[record.id])
        XCTAssertNil(location.project)
        XCTAssertEqual(location.order, 1)
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        XCTAssertEqual(run.workingDirectory, NSHomeDirectory())
        XCTAssertEqual(run.agentTitle(for: try XCTUnwrap(run.focusedPane)), "Independent conversation")

        let legacy = Data("{\"projects\":[],\"spaces\":[]}".utf8)
        XCTAssertTrue(try JSONDecoder().decode(WorkspaceDocument.self, from: legacy).sessions.isEmpty)
    }

    func testLegacyProjectsKeepTheirIDsPathsAndSessionTitles() throws {
        let projectID = UUID()
        let sessionID = UUID()
        let legacy = """
        [{"id":"\(projectID)","path":"/tmp/legacy","sessions":[
            {"id":"\(sessionID)","title":"Terminal","conversationTitle":"Named conversation"}
        ]}]
        """

        let document = try JSONDecoder().decode(WorkspaceDocument.self, from: Data(legacy.utf8))
        let project = try XCTUnwrap(document.projects.first)
        XCTAssertTrue(document.spaces.isEmpty)
        XCTAssertNil(project.spaceID)
        XCTAssertEqual(project.id, projectID)
        XCTAssertEqual(project.path, "/tmp/legacy")
        XCTAssertEqual(project.name, "legacy")
        XCTAssertEqual(project.sessions.first?.id, sessionID)
        XCTAssertEqual(project.sessions.first?.displayTitle, "Named conversation")
        XCTAssertNil(project.sessions.first?.workspace)
    }

    func testSpaceAndProjectMembershipSurviveSaving() throws {
        let space = try WorkspaceSpace(name: "  Research  ")
        let project = WorkspaceProject(path: "/tmp/research", spaceID: space.id)
        var document = WorkspaceDocument()
        document.spaces.append(space)
        document.projects.append(project)
        document.projects.append(WorkspaceProject(path: "/tmp/standalone"))

        let saved = try JSONEncoder().encode(document)
        let loaded = try JSONDecoder().decode(WorkspaceDocument.self, from: saved)
        XCTAssertEqual(loaded.spaces.first?.id, space.id)
        XCTAssertEqual(loaded.spaces.first?.name, "Research")
        XCTAssertEqual(loaded.projects.first?.id, project.id)
        XCTAssertEqual(loaded.projects.first?.spaceID, space.id)
        XCTAssertNil(loaded.projects.last?.spaceID)
    }
}
