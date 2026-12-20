import Foundation
import RemoteSSH
import XCTest
@testable import KanbanModule

final class KanbanModuleTests: XCTestCase {
    func testKanbanStoreAtomicMutateAndReloadRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-kanban-mod-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = KanbanStore(url: dir.appendingPathComponent("kanban.json"))
        let ticket = KanbanTicket(title: "Modulariser Kanban", description: "Target SwiftPM dédié", status: .todo)
        _ = try store.mutate { doc in
            doc.tickets.append(ticket)
        }

        let reloaded = try store.load().document
        XCTAssertEqual(reloaded.tickets.map(\.title), ["Modulariser Kanban"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.lockURL.path))
    }

    func testRemoteKanbanBridgeStableProjectUUIDIsDeterministic() {
        let connID = UUID()
        let a = RemoteKanbanBridge.stableProjectUUID(connectionID: connID, path: "/home/ubuntu/projets/termia/")
        let b = RemoteKanbanBridge.stableProjectUUID(connectionID: connID, path: "/home/ubuntu/projets/termia")
        XCTAssertEqual(a, b)
    }
}
