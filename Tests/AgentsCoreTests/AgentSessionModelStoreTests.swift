import Foundation
import SQLite3
import XCTest
@testable import AgentsCore

final class AgentSessionModelStoreTests: XCTestCase {
    private let id = "01a2bd45-9e74-78f3-90f9-e03783be159e"

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-\(UUID())")
        for folder in [".claude/projects/-tmp-app", ".codex", ".gemini/antigravity-cli/conversations"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    private func execute(_ sql: String, in url: URL) {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    func testClaudeSessionGivesTheLastAnswerOfTheMainConversation() throws {
        let home = try makeHome()
        func answer(_ model: String, _ effort: String, sidechain: Bool = false) -> String {
            #"{"type":"assistant","isSidechain":\#(sidechain),"effort":"\#(effort)","message":{"model":"\#(model)","content":[]}}"#
        }
        let lines = [answer("claude-sonnet-5-6", "low"), answer("claude-opus-5-6", "medium"), answer("claude-haiku-5-5", "low", sidechain: true),
                     answer("<synthetic>", "low"), #"{"type":"user","message":{"content":"\"assistant\""}}"#, "tronqué \"assistant\""]
        try lines.joined(separator: "\n").write(to: home.appendingPathComponent(".claude/projects/-tmp-app/\(id).jsonl"), atomically: true, encoding: .utf8)
        let store = AgentSessionModelStore(home: home)
        XCTAssertEqual(store.lastUse(agent: .claude, conversationID: id.uppercased()), AgentModelUse(model: "claude-opus-5-6", effort: "medium"))
        XCTAssertNil(store.lastUse(agent: .claude, conversationID: UUID().uuidString))
        XCTAssertNil(store.lastUse(agent: .claude, conversationID: "../\(id)"))
    }

    func testCodexThreadGivesModelAndEffortEvenAfterItsLastWriterQuit() throws {
        let home = try makeHome()
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE threads (id TEXT, model TEXT, reasoning_effort TEXT);
        INSERT INTO threads VALUES ('\(id)', 'gpt-6-luna', 'low'), ('00000000-0000-0000-0000-000000000001', NULL, NULL);
        """
        execute(sql, in: home.appendingPathComponent(".codex/state_5.sqlite"))
        let store = AgentSessionModelStore(home: home)
        XCTAssertEqual(store.lastUse(agent: .codex, conversationID: id), AgentModelUse(model: "gpt-6-luna", effort: "low"))
        XCTAssertNil(store.lastUse(agent: .codex, conversationID: "00000000-0000-0000-0000-000000000001"))
    }

    func testAgyConversationGivesTheModelOfTheLastFullRequest() throws {
        let home = try makeHome()
        func field(_ model: String) -> String {
            let bytes: [UInt8] = [0xE2, 0x01, UInt8(model.utf8.count)] + Array(model.utf8) + [0xF2, 0x01, 0x25]
            return "x'" + bytes.map { String(format: "%02x", $0) }.joined() + "'"
        }
        execute("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE gen_metadata (idx INTEGER, data BLOB, size INTEGER);
        INSERT INTO gen_metadata VALUES (0, \(field("gemini-4-neon-low")), 1), (1, \(field("gemini-4-neon-high")), 1), (2, 'gemini-4-neon', 1);
        """, in: home.appendingPathComponent(".gemini/antigravity-cli/conversations/\(id).db"))
        XCTAssertEqual(AgentSessionModelStore(home: home).lastUse(agent: .agy, conversationID: id), AgentModelUse(model: "gemini-4-neon-high"))
        XCTAssertNil(AgentSessionModelStore.agyModel(in: Data("Model: gemini-4-neon-high".utf8)))
    }
}
