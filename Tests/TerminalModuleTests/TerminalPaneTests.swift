import AppKit
import XCTest
@testable import TerminalModule
import AppUI
import AgentsCore

final class TerminalPaneTests: XCTestCase {
    func testAgentClearReturnsToTheShellForBothNativeAndLegacyProtocols() throws {
        _ = NSApplication.shared
        for (application, channel) in [("codex", "7501;"), ("claude-code", "7501;"), ("claude", "777;termia;"), ("antigravity", "7501;")] {
            let script = try makeScript("""
            #!/bin/sh
            printf '\\033]0;Agent task\\007\\033]\(channel)app=\(application):state=working\\007'
            IFS= read -r reply
            printf '\\033]\(channel)app=\(application):state=clear\\007shell-ready\\n'
            IFS= read -r reply
            """)
            let pane = TerminalPane(appearance: TerminalAppearance())
            defer { pane.stop() }
            let started = expectation(description: "\(application) detected")
            let cleared = expectation(description: "\(application) returned to shell")
            let exited = expectation(description: "shell exited")
            var didClear = false
            var shellExited = false
            pane.onProgramUpdate = { program, _ in
                if let program {
                    XCTAssertEqual(program.application, application)
                    started.fulfill()
                } else if !didClear {
                    didClear = true
                    XCTAssertFalse(shellExited, "Clearing the agent must not require the shell to exit")
                    cleared.fulfill()
                }
            }
            pane.onExit = { status in
                shellExited = true
                XCTAssertEqual(status, 0)
                exited.fulfill()
            }
            try pane.launch(shell: script.path, directory: script.deletingLastPathComponent().path)
            wait(for: [started], timeout: 5)
            pane.view.onInput?(Data("\n".utf8))
            wait(for: [cleared], timeout: 5)
            XCTAssertFalse(shellExited)
            pane.view.onInput?(Data("\n".utf8))
            wait(for: [exited], timeout: 5)
        }
    }

    func testShellExitClearsAnAgentThatDidNotSendAClearSequence() throws {
        _ = NSApplication.shared
        let script = try makeScript("""
        #!/bin/sh
        printf '\\033]7501;app=codex:state=working\\007'
        IFS= read -r reply
        """)
        let pane = TerminalPane(appearance: TerminalAppearance())
        defer { pane.stop() }
        let started = expectation(description: "agent detected")
        let exited = expectation(description: "shell exited")
        var cleared = false
        pane.onProgramUpdate = { program, _ in
            if program != nil { started.fulfill() }
            else { cleared = true }
        }
        pane.onExit = { status in
            XCTAssertEqual(status, 0)
            XCTAssertTrue(cleared, "The workspace must discard agent metadata before restarting the shell")
            exited.fulfill()
        }
        try pane.launch(shell: script.path, directory: script.deletingLastPathComponent().path)
        wait(for: [started], timeout: 5)
        pane.view.onInput?(Data("\n".utf8))
        wait(for: [exited], timeout: 5)
    }

    private func makeScript(_ source: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("shell-probe")
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
}
