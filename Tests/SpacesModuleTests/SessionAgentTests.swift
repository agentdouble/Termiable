import AppKit
import TerminalCore
import XCTest
@testable import SpacesModule
import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel

final class SessionAgentTests: XCTestCase {
    func testAgentMetadataTracksLivePanesAndClearsAfterTheLastAgentExits() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Terminal")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let first = try XCTUnwrap(run.focusedPane)
        XCTAssertFalse(run.refreshAgentMetadata())
        XCTAssertNil(record.agentLabel)

        first.program = try status("codex", state: "working")
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertEqual(record.agentLabel, "Codex")
        first.program = try status("codex", state: "idle")
        XCTAssertFalse(run.refreshAgentMetadata(), "Activity updates must not repeatedly save agent metadata")
        first.conversationTitle = "A renamed conversation"
        record.conversationTitle = first.conversationTitle
        XCTAssertEqual(record.agentLabel, "Codex")

        let second = try XCTUnwrap(run.addPane(beside: first.id, direction: .right))
        second.program = try status("claude-code", state: "blocked")
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertEqual(record.agentLabel, "Codex · Claude")
        second.program = try status("claude", state: "done")
        XCTAssertFalse(run.refreshAgentMetadata())
        first.program = nil
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertEqual(record.agentLabel, "Claude")
        first.program = try status("codex", state: "working")
        XCTAssertTrue(run.refreshAgentMetadata())
        run.removePane(first)
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertEqual(record.agentLabel, "Claude")
        second.program = nil
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertNil(first.conversationTitle)
        XCTAssertNil(second.conversationTitle)
        XCTAssertNil(record.agentLabel)
        XCTAssertEqual(record.displayTitle, "Terminal")
        XCTAssertFalse(run.hasAgents)
        XCTAssertFalse(run.refreshAgentMetadata(), "An ordinary shell must not repeatedly save cleared metadata")

        let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        XCTAssertNil(restored.agentLabel)
        XCTAssertNil(restored.agentApplications)
        XCTAssertEqual(restored.displayTitle, "Terminal")
    }

    func testExitingOneAgentRestoresTheOtherPanesTitleAndIdentity() throws {
        _ = NSApplication.shared
        let record = SessionRecord(title: "Terminal 2")
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
        let codex = try XCTUnwrap(run.focusedPane)
        let claude = try XCTUnwrap(run.addPane(beside: codex.id, direction: .right))
        codex.program = try status("codex", state: "working")
        codex.conversationTitle = "Codex task"
        codex.codexThreadID = UUID()
        claude.program = try status("claude-code", state: "blocked")
        claude.conversationTitle = "Claude task"
        record.conversationTitle = codex.conversationTitle
        XCTAssertTrue(run.refreshAgentMetadata())

        codex.program = nil
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertNil(codex.conversationTitle)
        XCTAssertNil(codex.codexThreadID, "A queued title lookup must not revive an exited Codex conversation")
        XCTAssertEqual(record.displayTitle, "Claude task")
        XCTAssertEqual(record.agentLabel, "Claude")
        XCTAssertTrue(run.hasAgents)

        claude.state = .stopping
        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertNil(claude.conversationTitle)
        XCTAssertNil(record.agentLabel)
        XCTAssertEqual(record.displayTitle, "Terminal 2")
    }

    func testAgentWaitingForInputKeepsItsTitleAndLogo() throws {
        _ = NSApplication.shared
        for (application, label) in [("codex", "Codex"), ("claude", "Claude"), ("claude-code", "Claude"), ("antigravity", "AGY")] {
            let record = SessionRecord(title: "Terminal")
            let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())
            let pane = try XCTUnwrap(run.focusedPane)
            pane.conversationTitle = "Current task"
            for state in ["working", "idle", "blocked", "done", "error"] {
                pane.program = try status(application, state: state)
                run.refreshAgentMetadata()
                XCTAssertEqual(record.agentLabel, label, "\(application): \(state)")
                XCTAssertEqual(record.displayTitle, "Current task", "\(application): \(state)")
                XCTAssertTrue(run.hasAgents)
            }
            pane.program = nil
            XCTAssertTrue(run.refreshAgentMetadata())
            XCTAssertEqual(record.displayTitle, "Terminal")
            XCTAssertNil(record.agentLabel)
        }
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

    func testAFreshShellDiscardsSavedAgentMetadataAndKeepsTheSessionName() throws {
        _ = NSApplication.shared
        let saved = SessionRecord(title: "Isolated Terminal 2")
        saved.directory = "/tmp/project"
        saved.spaceID = UUID()
        saved.agentApplications = ["codex", "claude"]
        saved.conversationTitle = "Previous task"
        let record = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(saved))
        let run = WorkspaceSession(record: record, project: nil, appearance: TerminalAppearance())

        XCTAssertTrue(run.refreshAgentMetadata())
        XCTAssertEqual(record.displayTitle, "Isolated Terminal 2")
        XCTAssertNil(record.agentLabel)
        XCTAssertNil(record.agentApplications)
        XCTAssertEqual(record.directory, saved.directory)
        XCTAssertEqual(record.spaceID, saved.spaceID)
        XCTAssertEqual(record.id, saved.id)
    }

    private func status(_ application: String, state: String) throws -> TerminalProgramStatus {
        let terminal = Terminal()
        terminal.feed(Array("\u{1b}]7501;app=\(application):state=\(state)\u{7}".utf8))
        return try XCTUnwrap(terminal.programStatus)
    }
}
