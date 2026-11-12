import Foundation
import XCTest
@testable import Termia

final class WorkspaceDocumentTests: XCTestCase {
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
