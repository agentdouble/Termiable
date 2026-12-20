import XCTest
@testable import SpacesModule
import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel

final class WorkspaceSessionIndexTests: XCTestCase {
    func testInterleavedAndOrphanedMembersKeepTheirVisibleOrder() throws {
        let first = try WorkspaceSpace(name: "First")
        let empty = try WorkspaceSpace(name: "Empty")
        let last = try WorkspaceSpace(name: "Last")
        let orphanID = UUID()
        let root = WorkspaceProject(path: "/tmp/root")
        let a = WorkspaceProject(path: "/tmp/a", spaceID: first.id)
        let b = WorkspaceProject(path: "/tmp/b", spaceID: last.id)
        let orphan = WorkspaceProject(path: "/tmp/orphan", spaceID: orphanID)
        for project in [root, a, b, orphan] {
            project.sessions = [SessionRecord(title: "1"), SessionRecord(title: "2")]
        }
        let standalone = [nil, last.id, orphanID, first.id].map { spaceID in
            let record = SessionRecord(title: "Standalone")
            record.spaceID = spaceID
            return record
        }
        let index = WorkspaceSessionIndex(projects: [root, b, orphan, a], sessions: standalone,
                                          spaces: [first, empty, last])
        let expected = a.sessions + [standalone[3]] + b.sessions + [standalone[1]]
            + root.sessions + orphan.sessions + [standalone[0], standalone[2]]
        for (order, record) in expected.enumerated() {
            XCTAssertEqual(index[record.id]?.order, order)
            let owner = [root, a, b, orphan].first { $0.sessions.contains { $0 === record } }
            XCTAssertTrue(index[record.id]?.project === owner)
        }
        XCTAssertNil(index[UUID()])
    }
}
