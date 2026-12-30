import AgentsCore
import XCTest
@testable import ChatableModule

final class StateFileWriterTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("state-writer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private final class Journal: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        var entries: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    private func document(_ text: String, workers: [CTOWorkerRecord]? = nil) -> ChatableTranscriptDocument {
        ChatableTranscriptDocument(messages: [ChatableMessage(role: .user, text: text)], ctoWorkers: workers)
    }

    func testWritesHappenOffTheMainThreadAndOnlyTheLastSnapshotWaits() {
        let writer = StateFileWriter()
        let journal = Journal()
        let gate = DispatchSemaphore(value: 0)
        let first = root.appendingPathComponent("a.json"), second = root.appendingPathComponent("b.json")
        let started = expectation(description: "first write")
        writer.schedule(first) {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            gate.wait()
            journal.add("a0")
        }
        wait(for: [started], timeout: 5)
        for index in 1...50 { writer.schedule(first) { journal.add("a\(index)") } }
        writer.schedule(second) { journal.add("b") }
        gate.signal()
        writer.flush()
        XCTAssertEqual(journal.entries, ["a0", "a50", "b"], "in order, without the snapshots already outdated")
    }

    func testAFailedWriteDoesNotStopTheNextOnes() {
        let writer = StateFileWriter()
        let journal = Journal()
        writer.schedule(root.appendingPathComponent("a.json")) { throw CocoaError(.fileWriteNoPermission) }
        writer.schedule(root.appendingPathComponent("b.json")) { journal.add("b") }
        writer.flush()
        XCTAssertEqual(journal.entries, ["b"])
    }

    func testTheLastSavedTranscriptIsAlwaysTheOneRead() {
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("tab.json"))
        for index in 0..<200 {
            store.saveLater(document("message \(index)"))
            if index.isMultiple(of: 20) { XCTAssertEqual(store.load().messages.first?.text, "message \(index)") }
        }
        XCTAssertTrue(store.exists)
        XCTAssertEqual(store.load().messages.first?.text, "message 199")
    }

    func testAScheduledSnapshotNeverComesBackOverALaterSaveOrRemoval() throws {
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("tab.json"))
        for index in 0..<30 {
            store.saveLater(document("ancien \(index)"))
            try store.save(document("récent \(index)"))
            StateFileWriter.shared.flush()
            XCTAssertEqual(store.load().messages.first?.text, "récent \(index)")
        }
        store.saveLater(document("fermé"))
        store.remove()
        StateFileWriter.shared.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    }

    func testConversationsArchivedInARowAreAllKept() {
        let archive = ChatableConversationArchive(directory: "/tmp/projet", rootDirectory: root)
        func conversation(_ id: UUID, _ text: String) -> ChatableArchivedConversation {
            ChatableArchivedConversation(id: id, directory: "/tmp/projet", title: text, agent: .claude, conversationIDs: [:],
                                         messages: [ChatableMessage(role: .user, text: text)], usage: nil, updatedAt: Date())
        }
        let ids = (0..<5).map { _ in UUID() }
        for round in 0..<4 { for id in ids { archive.upsertLater(conversation(id, "tour \(round)")) } }
        let loaded = archive.load()
        XCTAssertEqual(Set(loaded.map(\.id)), Set(ids))
        XCTAssertEqual(loaded.count, ids.count)
        XCTAssertTrue(loaded.allSatisfy { $0.title == "tour 3" })
        archive.upsertLater(conversation(UUID(), "effacé"))
        archive.clear()
        XCTAssertTrue(archive.load().isEmpty)
    }

    func testSavingTwoMegabytesDoesNotHoldTheMainThread() throws {
        let store = ChatableTranscriptStore(url: root.appendingPathComponent("tab.json"))
        let workers = (0..<110).map { index in
            CTOWorkerRecord(name: "worker \(index)", agent: .claude, relativePath: ".", directory: "/tmp", status: .done,
                            lastSummary: String(repeating: "Résumé du travail. ", count: 1_000))
        }
        let big = document("gros", workers: workers)
        try store.save(big)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as? Int)
        XCTAssertGreaterThan(size, 2_000_000)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { store.saveLater(big) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.05)
        XCTAssertEqual(store.load().ctoWorkers?.count, 110)
    }
}
