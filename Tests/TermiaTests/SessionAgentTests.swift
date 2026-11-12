import AppKit
import TerminalCore
import XCTest
@testable import Termia

final class SessionAgentTests: XCTestCase {
    func testDetectedIdentitiesSurviveIdleTitlesAndSavingAndSupportBothClaudeProtocols() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Terminal")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        XCTAssertFalse(run.rememberAgentIdentities())
        XCTAssertNil(record.agentLabel)

        first.program = try status("codex", state: "working")
        XCTAssertTrue(run.rememberAgentIdentities())
        XCTAssertEqual(record.agentLabel, "Codex")
        first.program = try status("codex", state: "idle")
        XCTAssertFalse(run.rememberAgentIdentities(), "Activity updates must not repeatedly save agent metadata")
        record.conversationTitle = "A renamed conversation"
        XCTAssertEqual(record.agentLabel, "Codex")

        let second = try XCTUnwrap(run.addPane(beside: first.id, direction: .right))
        second.program = try status("claude-code", state: "blocked")
        XCTAssertTrue(run.rememberAgentIdentities())
        XCTAssertEqual(record.agentLabel, "Codex · Claude")
        second.program = try status("claude", state: "done")
        XCTAssertFalse(run.rememberAgentIdentities())
        first.program = nil
        XCTAssertTrue(run.rememberAgentIdentities())
        XCTAssertEqual(record.agentLabel, "Claude")
        first.program = try status("codex", state: "working")
        XCTAssertTrue(run.rememberAgentIdentities())
        run.removePane(first)
        XCTAssertTrue(run.rememberAgentIdentities())
        XCTAssertEqual(record.agentLabel, "Claude")
        second.program = nil
        XCTAssertFalse(run.rememberAgentIdentities())

        let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored.agentLabel, "Claude")
        XCTAssertEqual(restored.displayTitle, "A renamed conversation")
    }

    func testLegacyAndUnknownSessionsDoNotGuessTheAgentFromTheirTitle() throws {
        let legacy = Data("{\"id\":\"\(UUID())\",\"title\":\"Codex and Claude\"}".utf8)
        let record = try JSONDecoder().decode(SessionRecord.self, from: legacy)
        XCTAssertNil(record.agentLabel)
        record.agentApplications = ["unknown-tool"]
        XCTAssertNil(record.agentLabel)
        record.agentApplications = ["claude", "codex", "claude"]
        XCTAssertEqual(record.agentLabel, "Codex · Claude")
    }

    private func status(_ application: String, state: String) throws -> TerminalProgramStatus {
        let terminal = Terminal()
        terminal.feed(Array("\u{1b}]7501;app=\(application):state=\(state)\u{7}".utf8))
        return try XCTUnwrap(terminal.programStatus)
    }
}
