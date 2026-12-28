import TerminalCore
import TerminalSession
import XCTest
@testable import Termia

/// Opt-in: never connects to a machine or writes remote files during the normal suite.
final class RemoteSSHIntegrationTests: XCTestCase {
    private func connection() throws -> SSHConnection {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TERMISH_TEST_SSH_HOST"] else { throw XCTSkip("Set TERMISH_TEST_SSH_HOST for the live SSH test.") }
        return try SSHConnection(name: "SSH integration", host: host,
            user: env["TERMISH_TEST_SSH_USER"] ?? "", identityFile: env["TERMISH_TEST_SSH_KEY"] ?? "").validated()
    }

    func testLiveRemoteFoldersWorktreeAndPersistentAgentTerminal() throws {
        let connection = try connection()
        _ = try RemoteExecution.probe(connection)
        try RemoteExecution.prepare(connection)
        let probeSource = """
        #!/bin/sh
        printf '\\033]7501;app=codex:state=working\\007\\033]0;codex | Remote SSH test\\007'
        read reply
        """
        let setup = """
        import base64, os, tempfile
        root = tempfile.mkdtemp(prefix='termish-ssh-test-')
        folder = os.path.join(root, "Project ' $ literal")
        os.mkdir(folder)
        probe = os.path.join(folder, 'termish-probe')
        with open(probe, 'w') as f:
            f.write(base64.b64decode('\(Data(probeSource.utf8).base64EncodedString())').decode())
        os.chmod(probe, 0o700)
        print(root)
        """
        let root = String(decoding: try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", setup])), as: UTF8.self).trimmingCharacters(in: .newlines)
        let paneID = UUID()
        let projectID = UUID(), worktreeID = UUID()
        defer {
            try? RemoteExecution.terminate(connection, panes: [paneID])
            try? RemoteSessionCatalog.remove(connection, id: paneID)
            let cleanup = """
            import os, shutil, sys
            root, project, session = sys.argv[1:]
            if os.path.basename(root).startswith('termish-ssh-test-'): shutil.rmtree(root)
            worktree = os.path.expanduser('~/.local/share/termish/worktrees/' + project + '/' + session)
            if os.path.isdir(worktree): shutil.rmtree(worktree)
            state = os.path.expanduser('~/.local/state/termish/' + sys.argv[4] + '.osc')
            if os.path.isfile(state): os.unlink(state)
            """
            _ = try? RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", cleanup, root, projectID.uuidString.lowercased(), worktreeID.uuidString.lowercased(), paneID.uuidString.lowercased()]))
        }
        let listing = try RemoteExecution.folders(connection, at: root)
        let project = try XCTUnwrap(listing.directories.first)
        XCTAssertEqual(project.name, "Project ' $ literal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.path))
        let git = "git -C " + ShellQuote.quote(project.path)
        _ = try RemoteExecution.run(connection, command: git + " init -q && " + git + " -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm initial")
        let worktree = try RemoteExecution.createWorktree(connection, projectPath: project.path, projectID: projectID, sessionID: worktreeID)
        XCTAssertTrue(worktree.sourceHasChanges)
        XCTAssertTrue(worktree.workspace.path.contains(worktreeID.uuidString.lowercased()))
        XCTAssertEqual(try RemoteExecution.folders(connection, at: worktree.workspace.path).path, worktree.workspace.rootPath)

        func attach() throws -> PTYSession {
            try PTYSession(shell: "/usr/bin/ssh", directory: NSHomeDirectory(), columns: 80, rows: 24,
                arguments: connection.arguments(interactive: true) + [RemoteExecution.terminalCommand(directory: project.path, paneID: paneID)])
        }
        let first = try attach()
        let working = expectation(description: "remote agent status and title through tmux")
        let terminal = Terminal(columns: 80, rows: 24)
        var sent = false, received = false, firstOutput = Data()
        first.onOutput = { [weak first] data in
            firstOutput.append(data)
            let replies = terminal.feed(data)
            if !replies.isEmpty { first?.send(Data(replies)) }
            if !sent, terminal.title == "Mimpli remote ready" {
                sent = true
                let command = "command -v codex; codex --version; PATH=\"$PWD:$PATH\" python3 \"$HOME/.local/share/termish/ssh-v1/agent.py\" termish-probe\n"
                first?.send(Data(command.utf8))
            }
            if !received, terminal.programStatus?.state == .working, terminal.title == "codex | Remote SSH test" {
                received = true; working.fulfill()
            }
        }
        wait(for: [working], timeout: 20)
        guard received else {
            XCTFail("Remote terminal output: " + String(decoding: firstOutput, as: UTF8.self).replacingOccurrences(of: "\u{1b}", with: "<ESC>"))
            first.stop(); return
        }
        XCTAssertTrue(String(decoding: firstOutput, as: UTF8.self).contains("/.local/share/termish/ssh-v1/bin/codex"), "Shell startup must preserve the agent wrappers")
        let record = SessionRecord(id: paneID, title: "Shared remote terminal")
        record.directory = project.path
        record.connectionID = connection.id
        record.remoteProjectPath = project.path
        let descriptor = try RemoteSessionCatalog.encode(record, projectPath: project.path)
        XCTAssertFalse(String(decoding: descriptor, as: UTF8.self).contains(connection.identityFile))
        try RemoteSessionCatalog.publish(connection, id: paneID, data: descriptor)
        var otherInstallation = connection
        otherInstallation.id = UUID()
        let discovered = try RemoteSessionCatalog.sessions(otherInstallation, projectPath: project.path)
        XCTAssertEqual(discovered.map(\.id), [paneID], "Another client must discover the same running session")
        let pidBefore = try RemoteExecution.run(connection, command: "tmux -L termish display-message -p -t " + ShellQuote.quote("termish-" + paneID.uuidString.lowercased()) + " '#{pane_pid}'")
        let detached = expectation(description: "SSH client detached")
        first.onExit = { _ in detached.fulfill() }
        first.stop()
        wait(for: [detached], timeout: 5)
        let second = try attach()
        defer { second.onExit = nil; second.stop() }
        let restored = expectation(description: "agent metadata replayed on reconnect")
        let reconnected = Terminal(columns: 100, rows: 32)
        var restoredOnce = false
        second.onOutput = { [weak second] data in
            let replies = reconnected.feed(data)
            if !replies.isEmpty { second?.send(Data(replies)) }
            if !restoredOnce, reconnected.programStatus?.state == .working,
               reconnected.title == "codex | Remote SSH test" {
                restoredOnce = true; restored.fulfill()
            }
        }
        wait(for: [restored], timeout: 15)
        let pidAfter = try RemoteExecution.run(connection, command: "tmux -L termish display-message -p -t " + ShellQuote.quote("termish-" + paneID.uuidString.lowercased()) + " '#{pane_pid}'")
        XCTAssertEqual(pidBefore, pidAfter, "Reconnect must attach to the existing process")
        let cleared = expectation(description: "agent exit clears its state")
        var clearOnce = false
        second.onOutput = { data in
            _ = reconnected.feed(data)
            if !clearOnce, reconnected.programStatus == nil { clearOnce = true; cleared.fulfill() }
        }
        second.send(Data("\n".utf8))
        wait(for: [cleared], timeout: 10)
        second.resize(columns: 104, rows: 39)
        let resized = expectation(description: "remote PTY resized and accepts input")
        var resizeOnce = false, raw = Data()
        second.onOutput = { data in
            raw.append(data)
            if !resizeOnce, String(decoding: raw, as: UTF8.self).contains("size:39 104") {
                resizeOnce = true; resized.fulfill()
            }
        }
        second.send(Data("printf 'size:'; stty size\n".utf8))
        wait(for: [resized], timeout: 10)
        try RemoteExecution.terminate(connection, panes: [paneID])
        XCTAssertTrue(try RemoteSessionCatalog.sessions(otherInstallation, projectPath: project.path).isEmpty)
    }

    /// Opt-in strictly read-only verification against a real Windows OpenSSH host.
    /// Set `TERMISH_TEST_WINDOWS_SSH_HOST=windows` to run; never creates or modifies remote files.
    func testLiveWindowsRemoteProbeFoldersAndInteractiveTerminalReadOnly() throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TERMISH_TEST_WINDOWS_SSH_HOST"], !host.isEmpty else {
            throw XCTSkip("Set TERMISH_TEST_WINDOWS_SSH_HOST for the live read-only Windows SSH test.")
        }
        RemoteExecution.clearCachedPlatform()
        defer { RemoteExecution.clearCachedPlatform() }

        let connection = try SSHConnection(
            name: "Windows ReadOnly",
            host: host,
            user: env["TERMISH_TEST_WINDOWS_SSH_USER"] ?? "",
            identityFile: env["TERMISH_TEST_WINDOWS_SSH_KEY"] ?? "",
            projectsRoot: "~",
            platform: .auto
        ).validated()

        let detected = try RemoteExecution.resolvePlatform(connection)
        XCTAssertEqual(detected, .windows)
        XCTAssertEqual(RemoteExecution.cachedPlatform(for: connection), .windows)

        let probed = try RemoteExecution.probe(connection)
        XCTAssertTrue(probed.contains("Windows"), "Unexpected probe output: \(probed)")
        XCTAssertNoThrow(try RemoteExecution.prepare(connection))

        let homeFolder = try RemoteExecution.folders(connection, at: "~")
        XCTAssertTrue(RemotePath.isWindowsDrivePath(homeFolder.path), "Expected Windows drive path: \(homeFolder.path)")
        XCTAssertFalse(homeFolder.directories.isEmpty)

        let envFolder = try RemoteExecution.folders(connection, at: "%USERPROFILE%")
        XCTAssertEqual(envFolder.path, homeFolder.path)

        let forwardSlashPath = homeFolder.path.replacingOccurrences(of: "\\", with: "/")
        let slashFolder = try RemoteExecution.folders(connection, at: forwardSlashPath)
        XCTAssertEqual(slashFolder.path, homeFolder.path)

        // CTO remote scope resolution, project discovery, and remote agent config read cleanly on Windows.
        let resolvedHome = try CTOScopeResolver.resolveRemote(requestedPath: ".", rootDirectory: homeFolder.path, connection: connection)
        XCTAssertEqual(resolvedHome.directory.lowercased(), homeFolder.path.lowercased())
        XCTAssertEqual(resolvedHome.relativePath, ".")
        if let firstSub = homeFolder.directories.first {
            let resolvedSub = try CTOScopeResolver.resolveRemote(requestedPath: firstSub.name, rootDirectory: homeFolder.path, connection: connection)
            XCTAssertEqual(resolvedSub.directory.lowercased(), firstSub.path.lowercased())
            XCTAssertEqual(resolvedSub.relativePath.lowercased(), firstSub.name.lowercased())
        }
        XCTAssertThrowsError(try CTOScopeResolver.resolveRemote(requestedPath: "..", rootDirectory: homeFolder.path, connection: connection))
        let discoveredProjects = CTOScopeResolver.discoverRemoteProjects(in: homeFolder.path, connection: connection, maxEntries: 10)
        XCTAssertFalse(discoveredProjects.isEmpty)
        let claudeConfig = ChatableAgentConfigResolver.loadRemote(for: .claude, connection: connection)
        XCTAssertFalse(claudeConfig.isFallback, "Windows remote Claude config discovery should succeed")

        // Interactive PowerShell terminal opens in target directory, emits readiness title, and exits cleanly.
        let paneID = UUID()
        let command = RemoteExecution.terminalCommand(for: connection, directory: homeFolder.path, paneID: paneID)
        let session = try PTYSession(
            shell: "/usr/bin/ssh",
            directory: NSHomeDirectory(),
            columns: 100,
            rows: 30,
            arguments: connection.arguments(interactive: true) + [command]
        )
        defer { session.onExit = nil; session.stop() }

        let ready = expectation(description: "Windows interactive terminal ready and echoes pwd")
        let exited = expectation(description: "Windows interactive terminal exited cleanly")
        let terminal = Terminal(columns: 100, rows: 30)
        var raw = Data()
        var sentProbe = false
        var sawPwd = false

        session.onExit = { _ in exited.fulfill() }
        session.onOutput = { [weak session] data in
            raw.append(data)
            let replies = terminal.feed(data)
            if !replies.isEmpty { session?.send(Data(replies)) }
            let text = String(decoding: raw, as: UTF8.self)
            if !sentProbe, terminal.title == "Mimpli remote ready" || text.contains("PS ") {
                sentProbe = true
                session?.send(Data("Write-Output ('TERMIA_PWD:' + (Get-Location).Path); exit 0\r".utf8))
            }
            if !sawPwd, text.contains("TERMIA_PWD:\(homeFolder.path)") {
                sawPwd = true
                ready.fulfill()
            }
        }

        wait(for: [ready, exited], timeout: 25)
    }
}
