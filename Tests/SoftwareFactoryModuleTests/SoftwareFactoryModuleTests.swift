import Foundation
import KanbanModule
import XCTest
@testable import SoftwareFactoryModule

final class SoftwareFactoryModuleTests: XCTestCase {
    func testSFRPCEnvelopeDecodesServiceStatusPayload() throws {
        let raw = Data(#"""
        {
          "ok": true,
          "schema_version": 1,
          "method": "status",
          "data": {
            "enabled": true,
            "loaded": true,
            "plist_installed": true,
            "kanban_file": "/tmp/kanban.json",
            "linked_jobs": 2,
            "tickets": 5,
            "paused_all": false,
            "paused_projects": ["legacy"],
            "auto_merge_all": true,
            "auto_merge_projects": []
          }
        }
        """#.utf8)
        let envelope = try JSONDecoder().decode(SFRPCEnvelope<SFServiceStatus>.self, from: raw)
        XCTAssertTrue(envelope.ok)
        XCTAssertEqual(envelope.data?.linkedJobs, 2)
        XCTAssertEqual(envelope.data?.tickets, 5)
        XCTAssertEqual(envelope.data?.pausedProjects, ["legacy"])
        XCTAssertEqual(envelope.data?.autoMergeAll, true)
    }
}
