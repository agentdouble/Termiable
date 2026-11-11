import Foundation
import SQLite3
import XCTest
@testable import Termia

final class CodexConversationTests: XCTestCase {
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
