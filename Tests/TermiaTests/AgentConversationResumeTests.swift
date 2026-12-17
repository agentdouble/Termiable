import AppKit
import SQLite3
import TerminalCore
import XCTest
@testable import Termia

final class AgentConversationResumeTests: XCTestCase {
    func testCodexProcessIdentityFallsBackToThreadWriterLock() {
        let id = UUID(), other = UUID()
        let lock = "/tmp/.codex/thread-writer-locks/\(id.uuidString.lowercased()).lock"
        let otherLock = "/tmp/.codex/thread-writer-locks/\(other.uuidString.lowercased()).lock"
        XCTAssertEqual(CodexProcessIdentity.thread(in: [lock]), id)
        XCTAssertNil(CodexProcessIdentity.thread(in: [lock, otherLock]))
        let rollout = "/tmp/.codex/sessions/2026/11/28/rollout-2026-11-28T10-00-00-\(other.uuidString.lowercased()).jsonl"
        XCTAssertEqual(CodexProcessIdentity.thread(in: [lock, rollout]), other, "Rollout takes precedence over lock")
    }

    func testAgyProcessIdentityPrefersPresenceLockAndRejectsAmbiguity() {
        let main = UUID(), sub = UUID()
        let presence = "/tmp/.gemini/antigravity-cli/presence/\(main.uuidString.lowercased()).lock"
        let mainDB = "/tmp/.gemini/antigravity-cli/conversations/\(main.uuidString.lowercased()).db"
        let mainWAL = "/tmp/.gemini/antigravity-cli/conversations/\(main.uuidString.lowercased()).db-wal"
        let subDB = "/tmp/.gemini/antigravity-cli/conversations/\(sub.uuidString.lowercased()).db"
        let otherPresence = "/tmp/.gemini/antigravity-cli/presence/\(sub.uuidString.lowercased()).lock"

        XCTAssertEqual(AgyProcessIdentity.conversation(in: [mainDB, mainWAL]), main)
        XCTAssertEqual(AgyProcessIdentity.conversation(in: [presence, mainDB, subDB]), main,
                       "Unique presence lock disambiguates the active conversation even if a subagent DB is open")
        XCTAssertNil(AgyProcessIdentity.conversation(in: [mainDB, subDB]))
        XCTAssertNil(AgyProcessIdentity.conversation(in: [presence, otherPresence]))
        XCTAssertNil(AgyProcessIdentity.conversation(in: ["/tmp/.gemini/antigravity-cli/conversation_summaries.db"]))
    }

    func testAgyConversationStoreReadsTitleAndPreviewFallback() throws {
        let root = try temporaryDirectory()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let titled = UUID(), previewOnly = UUID()
        let schema = """
        CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', preview TEXT NOT NULL DEFAULT '');
        INSERT INTO conversation_summaries VALUES ('\(titled.uuidString.lowercased())', 'Fix   AGY Resume', 'raw prompt');
        INSERT INTO conversation_summaries VALUES ('\(previewOnly.uuidString.lowercased())', '', 'First user message here');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        let store = AgyConversationStore(home: root)
        XCTAssertEqual(store.title(for: titled), AgyConversationStore.Title(text: "Fix AGY Resume", isFinal: true))
        XCTAssertEqual(store.title(for: previewOnly), AgyConversationStore.Title(text: "First user message here", isFinal: false))
        XCTAssertNil(store.title(for: UUID()))
    }

    func testClaudeProcessIdentityRequiresTranscriptAndMatchesPID() throws {
        let root = try temporaryDirectory()
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let projectDir = root.appendingPathComponent("projects/-tmp-my-project", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        XCTAssertEqual(ClaudeProcessIdentity.encodedProjectDirectory("/tmp/my.project_1"), "-tmp-my-project-1")

        let id = UUID()
        let payload = #"{"pid":4242,"sessionId":"\#(id.uuidString.lowercased())","cwd":"/tmp/my.project"}"#
        try payload.write(to: sessions.appendingPathComponent("4242.json"), atomically: true, encoding: .utf8)

        let identity = ClaudeProcessIdentity(home: root)
        XCTAssertNil(identity.sessionID(forForegroundPIDs: [4242]), "Fresh sessions without a transcript must not be resumed")
        XCTAssertEqual(identity.sessionID(forForegroundPIDs: [4242], requireTranscript: false), id)

        try "{}".write(to: projectDir.appendingPathComponent("\(id.uuidString.lowercased()).jsonl"), atomically: true, encoding: .utf8)
        XCTAssertEqual(identity.sessionID(forForegroundPIDs: [4242]), id)
        XCTAssertNil(identity.sessionID(forForegroundPIDs: [9999]))

        // Mismatched PID in filename vs JSON payload is ignored
        try payload.write(to: sessions.appendingPathComponent("4243.json"), atomically: true, encoding: .utf8)
        XCTAssertNil(identity.sessionID(forForegroundPIDs: [4243]))

        // Stale session file with startedAt far from the live process start time (PID reuse) is rejected.
        let selfPID = getpid()
        let stalePayload = #"{"pid":\#(selfPID),"sessionId":"\#(id.uuidString.lowercased())","cwd":"/tmp/my.project","startedAt":1000000000000}"#
        try stalePayload.write(to: sessions.appendingPathComponent("\(selfPID).json"), atomically: true, encoding: .utf8)
        XCTAssertNil(identity.sessionID(forForegroundPIDs: [selfPID], requireTranscript: false))
    }

    func testLocalTerminalPaneDecodesLegacyCodexAndMultiAgentRecords() throws {
        let paneID = UUID(), codexID = UUID(), claudeID = UUID(), agyID = UUID()
        let legacyJSON = Data("""
        {"id":"\(paneID.uuidString)","directory":"/tmp","codexThreadID":"\(codexID.uuidString)"}
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(LocalTerminalPane.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.codexThreadID, codexID)
        XCTAssertEqual(decodedLegacy.agentConversation, SavedAgentConversation(agent: .codex, id: codexID))

        for conversation in [
            SavedAgentConversation(agent: .codex, id: codexID),
            SavedAgentConversation(agent: .claude, id: claudeID),
            SavedAgentConversation(agent: .agy, id: agyID),
        ] {
            let pane = LocalTerminalPane(id: paneID, directory: "/tmp", agentConversation: conversation)
            let roundTripped = try JSONDecoder().decode(LocalTerminalPane.self, from: JSONEncoder().encode(pane))
            XCTAssertEqual(roundTripped.agentConversation, conversation)
            XCTAssertEqual(roundTripped.codexThreadID, conversation.agent == .codex ? conversation.id : nil)
        }
    }

    func testQuitAndReopenResumesActiveAgyConversationAndShowsTitle() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let agyHome = root.appendingPathComponent("agy-home", isDirectory: true)
        let conversationsDir = agyHome.appendingPathComponent("conversations", isDirectory: true)
        let presenceDir = agyHome.appendingPathComponent("presence", isDirectory: true)
        try FileManager.default.createDirectory(at: conversationsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)

        let conversationID = UUID()
        let dbFile = conversationsDir.appendingPathComponent("\(conversationID.uuidString.lowercased()).db")
        let lockFile = presenceDir.appendingPathComponent("\(conversationID.uuidString.lowercased()).lock")
        try Data().write(to: dbFile)
        try Data().write(to: lockFile)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(agyHome.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        let schema = """
        CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '', preview TEXT NOT NULL DEFAULT '');
        INSERT INTO conversation_summaries VALUES ('\(conversationID.uuidString.lowercased())', 'AGY Sidebar Title', 'prompt');
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let argumentsFile = root.appendingPathComponent("agy-arguments")
        let command = root.appendingPathComponent("agy")
        try """
        #!/bin/sh
        if [ "$1" = "--resume" ]; then printf '%s\\n' "$@" > \(ShellQuote.quote(argumentsFile.path)); fi
        exec 3< \(ShellQuote.quote(dbFile.path))
        exec 4< \(ShellQuote.quote(lockFile.path))
        printf '\\033]7501;state=idle:app=antigravity\\007\\033]0;agy-ready\\007'
        IFS= read -r answer
        exec 3<&-
        exec 4<&-
        printf '\\033]7501;state=clear:app=antigravity\\007\\033]0;agy-exited\\007'
        """.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)

        let envScript = "export PATH=" + ShellQuote.quote(root.path + ":/usr/bin:/bin")
            + "\nexport AGY_DATA_DIR=" + ShellQuote.quote(agyHome.path) + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try envScript.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }

        let originalZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        let originalAgyDir = ProcessInfo.processInfo.environment["AGY_DATA_DIR"]
        setenv("ZDOTDIR", root.path, 1)
        setenv("AGY_DATA_DIR", agyHome.path, 1)
        defer {
            if let originalZdot { setenv("ZDOTDIR", originalZdot, 1) } else { unsetenv("ZDOTDIR") }
            if let originalAgyDir { setenv("AGY_DATA_DIR", originalAgyDir, 1) } else { unsetenv("AGY_DATA_DIR") }
        }

        let record = SessionRecord(title: "Work")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)

        let first = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { first.stopAll() }
        _ = first.view
        first.loadProjects()
        let run = try XCTUnwrap(first.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        let started = expectation(description: "AGY started")
        pane.terminal.onTitle = { if $0 == "agy-ready" { started.fulfill() } }
        pane.terminal.view.onInput?(Data((ShellQuote.quote(command.path) + "\n").utf8))
        wait(for: [started], timeout: 8)
        XCTAssertEqual(pane.program?.application, "antigravity")
        XCTAssertEqual(pane.agyConversationID, conversationID)

        let titled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            run.record.displayTitle == "AGY Sidebar Title"
        }, object: nil)
        wait(for: [titled], timeout: 4)
        first.stopAll()

        let saved = try XCTUnwrap(store.load().sessions.first?.localTerminalState?.panes.first)
        XCTAssertEqual(saved.agentConversation, SavedAgentConversation(agent: .agy, id: conversationID))

        let second = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { second.stopAll() }
        _ = second.view
        second.loadProjects()
        let resumed = try XCTUnwrap(second.runs[record.id]?.focusedPane)
        let ready = expectation(description: "AGY resumed")
        resumed.terminal.onTitle = { if $0 == "agy-ready" { ready.fulfill() } }
        wait(for: [ready], timeout: 8)
        XCTAssertEqual(try String(contentsOf: argumentsFile, encoding: .utf8),
                       "--resume\n\(conversationID.uuidString.lowercased())\n")

        let exited = expectation(description: "AGY exited")
        resumed.terminal.onTitle = { if $0 == "agy-exited" { exited.fulfill() } }
        resumed.terminal.view.onInput?(Data("\n".utf8))
        wait(for: [exited], timeout: 8)
        second.stopAll()
        XCTAssertNil(try store.load().sessions.first?.localTerminalState?.panes.first?.agentConversation)
    }

    func testQuitAndReopenResumesActiveClaudeConversationAndSkipsDeletedTranscript() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        let sessionsDir = claudeHome.appendingPathComponent("sessions", isDirectory: true)
        let encodedProject = ClaudeProcessIdentity.encodedProjectDirectory(root.path)
        let projectDir = claudeHome.appendingPathComponent("projects/\(encodedProject)", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let sessionID = UUID()
        let transcript = projectDir.appendingPathComponent("\(sessionID.uuidString.lowercased()).jsonl")
        try "{\"type\":\"user\"}\n".write(to: transcript, atomically: true, encoding: .utf8)

        let argumentsFile = root.appendingPathComponent("claude-arguments")
        let command = root.appendingPathComponent("claude")
        try """
        #!/bin/sh
        if [ "$1" = "--resume" ]; then printf '%s\\n' "$@" > \(ShellQuote.quote(argumentsFile.path)); fi
        printf '{"pid":%s,"sessionId":"%s","cwd":"%s"}\\n' "$$" \(ShellQuote.quote(sessionID.uuidString.lowercased())) \(ShellQuote.quote(root.path)) > \(ShellQuote.quote(sessionsDir.path))/"$$.json"
        printf '\\033]7501;state=idle:app=claude-code\\007\\033]0;claude-ready\\007'
        IFS= read -r answer
        rm -f \(ShellQuote.quote(sessionsDir.path))/"$$.json"
        printf '\\033]7501;state=clear:app=claude-code\\007\\033]0;claude-exited\\007'
        """.write(to: command, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)

        let envScript = "export PATH=" + ShellQuote.quote(root.path + ":/usr/bin:/bin")
            + "\nexport CLAUDE_CONFIG_DIR=" + ShellQuote.quote(claudeHome.path) + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try envScript.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }

        let originalZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        let originalClaudeDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        setenv("ZDOTDIR", root.path, 1)
        setenv("CLAUDE_CONFIG_DIR", claudeHome.path, 1)
        defer {
            if let originalZdot { setenv("ZDOTDIR", originalZdot, 1) } else { unsetenv("ZDOTDIR") }
            if let originalClaudeDir { setenv("CLAUDE_CONFIG_DIR", originalClaudeDir, 1) } else { unsetenv("CLAUDE_CONFIG_DIR") }
        }

        let record = SessionRecord(title: "Work")
        record.directory = root.path
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)

        let first = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { first.stopAll() }
        _ = first.view
        first.loadProjects()
        let pane = try XCTUnwrap(first.runs[record.id]?.focusedPane)
        let started = expectation(description: "Claude started")
        pane.terminal.onTitle = { if $0 == "claude-ready" { started.fulfill() } }
        pane.terminal.view.onInput?(Data((ShellQuote.quote(command.path) + "\n").utf8))
        wait(for: [started], timeout: 8)
        XCTAssertEqual(pane.program?.application, "claude-code")
        XCTAssertEqual(pane.claudeSessionID, sessionID)
        first.stopAll()

        let saved = try XCTUnwrap(store.load().sessions.first?.localTerminalState?.panes.first)
        XCTAssertEqual(saved.agentConversation, SavedAgentConversation(agent: .claude, id: sessionID))

        let second = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { second.stopAll() }
        _ = second.view
        second.loadProjects()
        let resumed = try XCTUnwrap(second.runs[record.id]?.focusedPane)
        let ready = expectation(description: "Claude resumed")
        resumed.terminal.onTitle = { if $0 == "claude-ready" { ready.fulfill() } }
        wait(for: [ready], timeout: 8)
        XCTAssertEqual(try String(contentsOf: argumentsFile, encoding: .utf8),
                       "--resume\n\(sessionID.uuidString.lowercased())\n")

        let exited = expectation(description: "Claude exited")
        resumed.terminal.onTitle = { if $0 == "claude-exited" { exited.fulfill() } }
        resumed.terminal.view.onInput?(Data("\n".utf8))
        wait(for: [exited], timeout: 8)
        second.stopAll()
        XCTAssertNil(try store.load().sessions.first?.localTerminalState?.panes.first?.agentConversation)

        // If a saved Claude transcript was deleted on disk, reopening skips --resume and opens a clean shell.
        try FileManager.default.removeItem(at: argumentsFile)
        try FileManager.default.removeItem(at: transcript)
        let staleDoc = try store.load()
        let stalePaneID = try XCTUnwrap(staleDoc.sessions.first?.localTerminalState?.panes.first?.id)
        staleDoc.sessions[0].localTerminalState = LocalTerminalState(
            tabs: [TerminalTabSnapshot(id: stalePaneID, number: 1, layout: .pane(stalePaneID), activePaneID: stalePaneID)],
            selectedTabID: stalePaneID,
            panes: [LocalTerminalPane(id: stalePaneID, directory: root.path,
                                      agentConversation: SavedAgentConversation(agent: .claude, id: sessionID))]
        )
        try store.save(staleDoc)

        let third = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { third.stopAll() }
        _ = third.view
        third.loadProjects()
        let cleanPane = try XCTUnwrap(third.runs[record.id]?.focusedPane)
        let shellReady = expectation(description: "plain shell responds")
        cleanPane.terminal.onTitle = { if $0 == "plain-shell" { shellReady.fulfill() } }
        cleanPane.terminal.view.onInput?(Data("printf '\\033]0;plain-shell\\007'\n".utf8))
        wait(for: [shellReady], timeout: 8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: argumentsFile.path))
    }

    func testImmediateFailedResumeClearsSavedConversationInsteadOfLooping() throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let failingCodex = root.appendingPathComponent("codex")
        try """
        #!/bin/sh
        exit 1
        """.write(to: failingCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failingCodex.path)

        let envScript = "export PATH=" + ShellQuote.quote(root.path + ":/usr/bin:/bin") + "\n"
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            try envScript.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let originalZdot = ProcessInfo.processInfo.environment["ZDOTDIR"]
        setenv("ZDOTDIR", root.path, 1)
        defer {
            if let originalZdot { setenv("ZDOTDIR", originalZdot, 1) } else { unsetenv("ZDOTDIR") }
        }

        let record = SessionRecord(title: "Work")
        record.directory = root.path
        let paneID = UUID()
        let threadID = UUID()
        record.localTerminalState = LocalTerminalState(
            tabs: [TerminalTabSnapshot(id: paneID, number: 1, layout: .pane(paneID), activePaneID: paneID)],
            selectedTabID: paneID,
            panes: [LocalTerminalPane(id: paneID, directory: root.path,
                                      agentConversation: SavedAgentConversation(agent: .codex, id: threadID))]
        )
        var document = WorkspaceDocument()
        document.sessions = [record]
        document.selectedSessionID = record.id
        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)

        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        defer { controller.stopAll() }
        _ = controller.view
        controller.loadProjects()
        let pane = try XCTUnwrap(controller.runs[record.id]?.focusedPane)
        let shellReady = expectation(description: "login shell takes over after failed resume")
        pane.terminal.onTitle = { if $0 == "recovered-shell" { shellReady.fulfill() } }
        pane.terminal.view.onInput?(Data("printf '\\033]0;recovered-shell\\007'\n".utf8))
        wait(for: [shellReady], timeout: 8)
        XCTAssertTrue(pane.terminal.isForegroundShell)
        controller.stopAll()
        XCTAssertNil(try store.load().sessions.first?.localTerminalState?.panes.first?.agentConversation,
                     "Returning to the login shell after a failed resume must clear the broken saved conversation")
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}
