import Foundation
import SQLite3
import XCTest
@testable import AgentsCore
import AppUI

final class CodexConversationTests: XCTestCase {
    func testOpenRolloutIdentifiesOnlyOneExactConversation() {
        let id = UUID(), other = UUID()
        func path(_ id: UUID) -> String { "/tmp/custom home/sessions/2026/11/13/rollout-2026-11-13T18-18-28-\(id).jsonl" }
        XCTAssertEqual(CodexProcessIdentity.thread(in: [path(id), path(id), "/tmp/state_5.sqlite"]), id)
        XCTAssertNil(CodexProcessIdentity.thread(in: [path(id), path(other)]))
        XCTAssertNil(CodexProcessIdentity.thread(in: ["/tmp/\(id).jsonl", path(id) + ".bak"]))
    }

    func testDefaultTitleUsesTheParentRepositoryName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("repo-\(UUID())")
        let child = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".git"))
        let names = CodexTerminalTitle.projectNames(for: child.path)
        let shortened = String(root.lastPathComponent.prefix(21)) + "..."
        XCTAssertTrue(names.contains(shortened))
        XCTAssertEqual(CodexTerminalTitle.conversation(in: "⠋ Refactor | \(shortened)", projectNames: names), .name("Refactor"))
        XCTAssertNil(CodexTerminalTitle.conversation(in: "⠋ \(shortened)", projectNames: names))
    }

    func testExplicitTitleKeepsTheThreadIdentifier() {
        let id = UUID()
        XCTAssertEqual(CodexTerminalTitle.conversation(in: "codex | \(id)", projectNames: []), .thread(id))
        XCTAssertEqual(CodexTerminalTitle.conversation(in: "codex | Fix | build", projectNames: []), .name("Fix | build"))
        let prefix = String(id.uuidString.lowercased().prefix(29))
        XCTAssertEqual(CodexTerminalTitle.conversation(in: "codex | \(prefix)...", projectNames: []), .threadPrefix(prefix))
    }

    func testTruncatedIdentifierResolvesOnlyAUniqueLocalThread() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let id = try XCTUnwrap(UUID(uuidString: "12345678-1234-1234-1234-123456789abc"))
        let prefix = String(id.uuidString.lowercased().prefix(29))
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE threads (id TEXT PRIMARY KEY); INSERT INTO threads VALUES ('\(id.uuidString.lowercased())');", nil, nil, nil), SQLITE_OK)
        let store = CodexConversationStore(home: root)
        XCTAssertEqual(store.thread(matching: prefix), id)
        XCTAssertNil(store.thread(matching: "1234%"))
        XCTAssertNil(store.thread(matching: String(UUID().uuidString.lowercased().prefix(29))))
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO threads VALUES ('12345678-1234-1234-1234-123456789abd');", nil, nil, nil), SQLITE_OK)
        XCTAssertNil(store.thread(matching: prefix), "Never choose a conversation from an ambiguous title")
    }

    func testLocalTitleLookupReadsTheExactThread() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let id = UUID()
        let unrelated = UUID()
        let schema = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, first_user_message TEXT);
        INSERT INTO threads VALUES ('\(id.uuidString.lowercased())', '', 'First   prompt');
        INSERT INTO threads VALUES ('\(unrelated.uuidString.lowercased())', 'Other conversation', '');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let store = CodexConversationStore(home: root)
        XCTAssertEqual(store.title(for: id), "First prompt")
        XCTAssertEqual(store.title(for: unrelated), "Other conversation")
        XCTAssertNil(store.title(for: UUID()))
    }
}
