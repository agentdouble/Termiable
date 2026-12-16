import Foundation
import TerminalCore
import TerminalSession
import XCTest

final class PTYSessionTests: XCTestCase {
    func testOpenFilesBelongToEachTerminalsForegroundJobAndDisappearWhenItExits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [root.appendingPathComponent("first"), root.appendingPathComponent("second")]
        for file in files { try Data().write(to: file) }
        let script = root.appendingPathComponent("job.sh")
        try "exec 3< \"$1\"; printf '\\033]0;ready\\007'; read -r answer\n"
            .write(to: script, atomically: true, encoding: .utf8)
        var sessions: [PTYSession] = []
        defer { sessions.forEach { $0.stop() } }
        for (index, file) in files.enumerated() {
            let session = try PTYSession(shell: "/bin/zsh", directory: root.path, columns: 80, rows: 24,
                                         arguments: ["-f"])
            sessions.append(session)
            let ready = expectation(description: "foreground job \(index) has its file open")
            let terminal = Terminal()
            session.onOutput = {
                terminal.feed($0)
                if terminal.title == "ready" { ready.fulfill(); session.onOutput = nil }
            }
            // zsh owns the PTY; its foreground child holds the file instead of the shell itself.
            session.send(Data(("/bin/sh '" + script.path + "' '" + file.path + "'\n").utf8))
            wait(for: [ready], timeout: 5)
        }
        func paths(_ session: PTYSession) -> Set<String> {
            Set(session.foregroundFilePaths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        }
        for (index, session) in sessions.enumerated() {
            XCTAssertTrue(paths(session).contains(files[index].resolvingSymlinksInPath().path))
            XCTAssertFalse(paths(session).contains(files[1 - index].resolvingSymlinksInPath().path))
        }
        let returned = expectation(description: "job exited and shell regained the foreground")
        let terminal = Terminal()
        sessions[0].onOutput = {
            terminal.feed($0)
            if terminal.title == "returned" { returned.fulfill(); sessions[0].onOutput = nil }
        }
        sessions[0].send(Data("\nprintf '\\033]0;returned\\007'\n".utf8))
        wait(for: [returned], timeout: 5)
        XCTAssertFalse(paths(sessions[0]).contains(files[0].resolvingSymlinksInPath().path))
        sessions.forEach { $0.onOutput = nil }
    }

    func testExplicitProcessArgumentsPreserveLiteralShellMetacharacters() throws {
        let done = expectation(description: "process arguments")
        let literal = "folder ' $HOME ; $(id) `id`"
        let session = try PTYSession(shell: "/bin/sh", directory: "/", columns: 80, rows: 24,
            environment: ["TERMISH_ARGUMENT_TEST": "isolated"],
            arguments: ["-c", "printf '%s:%s' \"$TERMISH_ARGUMENT_TEST\" \"$1\"", "probe", literal])
        var output = Data()
        session.onOutput = { output.append($0) }
        session.onExit = { status in
            XCTAssertEqual(status, 0)
            XCTAssertEqual(String(decoding: output, as: UTF8.self), "isolated:" + literal)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testZshIntegrationPreservesUserFilesAndRestoresAgentPathAfterTheirRC() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Termish Shell \(UUID())")
        let user = root.appendingPathComponent("User"), commands = root.appendingPathComponent("Commands")
        try FileManager.default.createDirectory(at: user, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: commands, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let rc = "export TERMISH_TEST_USER_RC=yes\nexport PATH=/usr/bin:/bin\n"
        try rc.write(to: user.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let integration = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/shell-integration")
        let session = try PTYSession(shell: "/bin/zsh", directory: root.path, columns: 200, rows: 24,
                                     environment: ["ZDOTDIR": integration.path, "TERMISH_ORIGINAL_ZDOTDIR": user.path,
                                                   "TERMISH_ORIGINAL_ZDOTDIR_SET": "1", "TERMISH_AGENT_COMMANDS": commands.path])
        let done = expectation(description: "interactive shell completed")
        var output = Data()
        session.onOutput = { output.append($0) }
        session.onExit = { status in
            let text = String(decoding: output, as: UTF8.self)
            XCTAssertEqual(status, 0)
            XCTAssertTrue(text.contains("USER_RC=yes"), text)
            XCTAssertTrue(text.contains("FIRST_PATH=\(commands.path)"), text)
            XCTAssertTrue(text.contains("DOTDIR=\(user.path)"), text)
            done.fulfill()
        }
        session.send(Data("printf 'USER_RC=%s\\nFIRST_PATH=%s\\nDOTDIR=%s\\n' \"$TERMISH_TEST_USER_RC\" \"${path[1]}\" \"$ZDOTDIR\"; exit\n".utf8))
        waitForExpectations(timeout: 10)
        session.onOutput = nil; session.onExit = nil
        XCTAssertEqual(try String(contentsOf: user.appendingPathComponent(".zshrc")), rc)
    }

    func testPaneEnvironmentIsPassedWithoutChangingTheParentOrOtherShells() throws {
        let script = try makeScript("#!/bin/sh\nprintf 'browser=%s\\n' \"${TERMISH_TEST_BROWSER-unset}\"\n")
        var sessions: [PTYSession] = []
        for value in ["pane-a", "pane-b", "unset"] {
            let env = value == "unset" ? [:] : ["TERMISH_TEST_BROWSER": value]
            let session = try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path,
                                         columns: 80, rows: 24, environment: env)
            let done = expectation(description: value)
            var output = Data()
            session.onOutput = { output.append($0) }
            session.onExit = { status in
                XCTAssertEqual(status, 0)
                XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("browser=\(value)"))
                done.fulfill()
            }
            sessions.append(session)
        }
        waitForExpectations(timeout: 5)
        XCTAssertNil(getenv("TERMISH_TEST_BROWSER"))
        sessions.forEach { $0.onOutput = nil; $0.onExit = nil }
    }

    func testSixteenConcurrentShellsKeepUnicodeOutputAndReleaseTheirSessions() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf '\\033[32m'
        i=0
        while [ "$i" -lt 2000 ]; do
            printf 'Résumé 界 %04d\\n' "$i"
            i=$((i + 1))
        done
        printf '\\033[0mEND:%s\\n' "${PWD##*/}"
        """)
        var references: [WeakSession] = []
        var sessions: [PTYSession] = []
        for number in 0..<16 {
            let folder = script.deletingLastPathComponent().appendingPathComponent("Équipe \(number)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let session = try PTYSession(shell: script.path, directory: folder.path, columns: 80, rows: 12)
            let terminal = Terminal(columns: 80, rows: 12, historyLimit: 32)
            var byteCount = 0
            let exited = expectation(description: "shell \(number) completed")
            session.onOutput = { chunk in
                byteCount += chunk.count
                terminal.feed(chunk)
            }
            session.onExit = { status in
                XCTAssertEqual(status, 0)
                XCTAssertGreaterThan(byteCount, 20_000)
                XCTAssertEqual(terminal.historyCount, 32)
                let visible = (0..<terminal.rows).map { terminal.line(at: $0).map(\.text).joined() }
                XCTAssertTrue(visible.contains("Résumé 界 1999"), "\(visible)")
                XCTAssertTrue(visible.contains("END:\(folder.lastPathComponent)"), "\(visible)")
                exited.fulfill()
            }
            sessions.append(session)
            references.append(WeakSession(session))
        }
        waitForExpectations(timeout: 15)
        for session in sessions {
            session.onOutput = nil
            session.onExit = nil
        }
        sessions.removeAll()
        // Let the final exit callback and queued dispatch cancellations finish first.
        let released = expectation(description: "completed sessions released")
        DispatchQueue.main.async {
            XCTAssertTrue(references.allSatisfy { $0.value == nil },
                          "Sessions still retained: \(references.compactMap { $0.value?.pid })")
            released.fulfill()
        }
        wait(for: [released], timeout: 5)
    }

    func testEmptyLocaleVariablesUseUTF8AndExplicitLocalesArePreserved() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf 'lang=%s all=%s ctype=%s\\n' "${LANG-unset}" "${LC_ALL-unset}" "${LC_CTYPE-unset}"
        /usr/bin/locale charmap
        """)
        for (environment, expected, charset) in [
            (["LANG": "", "LC_ALL": "", "LC_CTYPE": ""],
             "lang=en_US.UTF-8 all=unset ctype=unset", "UTF-8"),
            (["LANG": "C", "LC_ALL": nil, "LC_CTYPE": nil],
             "lang=C all=unset ctype=unset", "US-ASCII"),
            (["LANG": nil, "LC_ALL": nil, "LC_CTYPE": "C"],
             "lang=unset all=unset ctype=C", "US-ASCII"),
        ] as [([String: String?], String, String)] {
            let session = try withEnvironment(environment) {
                try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path,
                               columns: 80, rows: 24)
            }
            let exited = expectation(description: expected)
            var output = Data()
            session.onOutput = { output.append($0) }
            session.onExit = { status in
                let text = String(decoding: output, as: UTF8.self)
                XCTAssertEqual(status, 0)
                XCTAssertTrue(text.contains(expected), text)
                XCTAssertTrue(text.contains(charset), text)
                exited.fulfill()
            }
            wait(for: [exited], timeout: 5)
            session.onOutput = nil
        }
    }

    func testFileListingUsesColorsOnTheTTYButNotInPipes() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf 'clicolor=%s\\n' "$CLICOLOR"
        printf 'tty-start\\n'
        /bin/ls -d .
        printf 'pipe-start\\n'
        /bin/ls -d . | /bin/cat
        printf 'pipe-end\\n'
        """)
        let session = try withEnvironment(["CLICOLOR": nil, "CLICOLOR_FORCE": nil, "NO_COLOR": nil]) {
            try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path,
                           columns: 80, rows: 24)
        }
        let exited = expectation(description: "colored listing completed")
        var output = Data()
        session.onOutput = { output.append($0) }
        session.onExit = { status in
            let text = String(decoding: output, as: UTF8.self)
            XCTAssertEqual(status, 0)
            XCTAssertTrue(text.contains("clicolor=1"), text)
            let sections = text.components(separatedBy: "pipe-start")
            XCTAssertEqual(sections.count, 2, text)
            XCTAssertTrue(sections.first?.contains("\u{1b}[") == true, text)
            XCTAssertFalse(sections.last?.contains("\u{1b}[") == true, text)
            XCTAssertTrue(text.contains("pipe-end"), text)
            exited.fulfill()
        }
        wait(for: [exited], timeout: 5)
        session.onOutput = nil
    }

    func testExplicitShellColorPreferencesArePreserved() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf 'clicolor=%s no_color=%s\\n' "${CLICOLOR-unset}" "${NO_COLOR-unset}"
        """)
        for (environment, expected) in [
            (["CLICOLOR": "0", "NO_COLOR": nil], "clicolor=0 no_color=unset"),
            (["CLICOLOR": "", "NO_COLOR": nil], "clicolor= no_color=unset"),
            (["CLICOLOR": nil, "NO_COLOR": "1"], "clicolor=unset no_color=1"),
        ] as [([String: String?], String)] {
            let session = try withEnvironment(environment) {
                try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path,
                               columns: 80, rows: 24)
            }
            let exited = expectation(description: expected)
            var output = Data()
            session.onOutput = { output.append($0) }
            session.onExit = { status in
                XCTAssertEqual(status, 0)
                XCTAssertTrue(String(decoding: output, as: UTF8.self).contains(expected))
                exited.fulfill()
            }
            wait(for: [exited], timeout: 5)
            session.onOutput = nil
        }
    }

    func testTTYInputOutputResizeAndExit() throws {
        let script = try makeScript("""
        #!/bin/sh
        test -t 0 && test -t 1 || exit 4
        test "$TERM" = xterm-256color || exit 5
        printf 'initial:'
        stty size
        IFS= read -r line
        printf 'input:%s\\n' "$line"
        printf 'resized:'
        stty size
        exit 7
        """)

        let exited = expectation(description: "PTY child reaped")
        let session = try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path, columns: 80, rows: 24)
        var output = Data()
        var sentInput = false
        session.onOutput = { chunk in
            output.append(chunk)
            let text = String(decoding: output, as: UTF8.self)
            if !sentInput && text.contains("initial:24 80") {
                sentInput = true
                session.resize(columns: 104, rows: 39)
                XCTAssertTrue(session.send(Data("hello\n".utf8)))
            }
        }
        session.onExit = { status in
            XCTAssertEqual(status, 7 << 8)
            let text = String(decoding: output, as: UTF8.self)
            XCTAssertTrue(text.contains("input:hello"), text)
            XCTAssertTrue(text.contains("resized:39 104"), text)
            exited.fulfill()
        }
        wait(for: [exited], timeout: 5)
        session.onOutput = nil
    }

    func testImmediateExecFailureIsReaped() throws {
        let exited = expectation(description: "failed child reaped")
        let session = try PTYSession(shell: "/nonexistent/termia-shell", directory: "/",
                                     columns: 80, rows: 24)
        session.onExit = { status in
            XCTAssertEqual(status, 127 << 8)
            exited.fulfill()
        }
        wait(for: [exited], timeout: 5)
        XCTAssertFalse(session.send(Data([0x0d])))
    }

    func testViDrawsAndRestoresTheShellScreen() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf 'shell-before\\n'
        printf 'visible-in-vi\\n' > sample.txt
        /usr/bin/vi -Nu NONE -i NONE -n -R sample.txt || exit $?
        printf 'shell-after\\n'
        """)
        let terminal = Terminal(columns: 80, rows: 24)
        let exited = expectation(description: "vi returned to the shell")
        let session = try PTYSession(shell: script.path, directory: script.deletingLastPathComponent().path,
                                     columns: 80, rows: 24)
        var sentQuit = false
        session.onOutput = { chunk in
            let reply = terminal.feed(chunk)
            if !reply.isEmpty { session.send(Data(reply)) }
            let firstLine = terminal.line(at: 0).map(\.text).joined()
            if !sentQuit && firstLine == "visible-in-vi" {
                sentQuit = true
                session.send(Data(":q\r".utf8))
            }
        }
        session.onExit = { status in
            XCTAssertEqual(status, 0)
            XCTAssertTrue(sentQuit)
            let visible = (0..<terminal.rows).map { terminal.line(at: $0).map(\.text).joined() }
            XCTAssertTrue(visible.contains("shell-before"), "\(visible)")
            XCTAssertTrue(visible.contains("shell-after"), "\(visible)")
            exited.fulfill()
        }
        wait(for: [exited], timeout: 5)
        session.onOutput = nil
    }

    func testConcurrentShellsKeepDirectoriesAndInputSeparate() throws {
        let script = try makeScript("""
        #!/bin/sh
        printf 'ready:%s\\n' "${PWD##*/}"
        IFS= read -r text
        printf 'reply:%s:%s\\n' "${PWD##*/}" "$text"
        """)
        let root = script.deletingLastPathComponent()
        let sessions = try ["alpha ' $ project", "beta project"].map { label -> PTYSession in
            let folder = root.appendingPathComponent(label)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let session = try PTYSession(shell: script.path, directory: folder.path, columns: 80, rows: 24)
            let exited = expectation(description: "\(label) exited")
            var received = Data()
            var sent = false
            session.onOutput = { [weak session] chunk in
                received.append(chunk)
                let output = String(decoding: received, as: UTF8.self)
                if !sent, output.contains("ready:\(label)") {
                    sent = true
                    XCTAssertTrue(session?.send(Data("input-\(label)\n".utf8)) == true)
                }
            }
            session.onExit = { status in
                let output = String(decoding: received, as: UTF8.self)
                XCTAssertEqual(status, 0)
                XCTAssertTrue(output.contains("reply:\(label):input-\(label)"), output)
                XCTAssertEqual(output.components(separatedBy: "reply:").count, 2, output)
                exited.fulfill()
            }
            return session
        }
        withExtendedLifetime(sessions) { waitForExpectations(timeout: 5) }
    }

    func testChildDoesNotInheritParentFileDescriptorOrHoldFlockAfterParentCloses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let lockFile = root.appendingPathComponent("parent.lock")
        var parentFD = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(parentFD, 3, "Expected valid non-stdio file descriptor, errno=\(errno)")
        defer { if parentFD >= 0 { close(parentFD) } }
        XCTAssertEqual(fcntl(parentFD, F_GETFD) & FD_CLOEXEC, 0)
        XCTAssertEqual(flock(parentFD, LOCK_EX), 0, "Failed to acquire initial flock, errno=\(errno)")

        let probeFD = open(lockFile.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(probeFD, 0, "Failed to open probe fd, errno=\(errno)")
        defer { if probeFD >= 0 { close(probeFD) } }
        XCTAssertEqual(flock(probeFD, LOCK_EX | LOCK_NB), -1)
        XCTAssertEqual(errno, EWOULDBLOCK)

        let script = try makeScript("""
        #!/bin/sh
        if [ -e "/dev/fd/$1" ]; then
            printf 'FD_STATE=open\\n'
        else
            printf 'FD_STATE=closed\\n'
        fi
        printf 'READY\\n'
        IFS= read -r _
        printf 'DONE\\n'
        """)

        let ready = expectation(description: "child reported fd state and is waiting")
        let exited = expectation(description: "child exited cleanly")
        let session = try PTYSession(
            shell: script.path,
            directory: root.path,
            columns: 80,
            rows: 24,
            arguments: [String(parentFD)]
        )
        defer { session.stop() }

        var output = Data()
        var signaledReady = false
        session.onOutput = { chunk in
            output.append(chunk)
            let text = String(decoding: output, as: UTF8.self)
            if !signaledReady, text.contains("READY") {
                signaledReady = true
                ready.fulfill()
            }
        }
        session.onExit = { status in
            XCTAssertEqual(status, 0)
            let text = String(decoding: output, as: UTF8.self)
            XCTAssertTrue(text.contains("DONE"), text)
            exited.fulfill()
        }

        wait(for: [ready], timeout: 5)

        let initialOutput = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(initialOutput.contains("FD_STATE=closed"), initialOutput)
        XCTAssertFalse(initialOutput.contains("FD_STATE=open"), initialOutput)

        let childPaths = Set(session.foregroundFilePaths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
        XCTAssertFalse(childPaths.contains(lockFile.resolvingSymlinksInPath().path))

        // Close parentFD without calling LOCK_UN first: if the child inherited parentFD,
        // the open file description stays alive in the child and keeps the flock held.
        XCTAssertEqual(close(parentFD), 0)
        parentFD = -1

        XCTAssertEqual(flock(probeFD, LOCK_EX | LOCK_NB), 0, "Child kept flock held after parent closed FD, errno=\(errno)")
        flock(probeFD, LOCK_UN)

        XCTAssertTrue(session.send(Data("\n".utf8)))
        wait(for: [exited], timeout: 5)
        session.onOutput = nil
        session.onExit = nil
    }

    func testStopTerminatesSIGHUPIgnoringForegroundAndDetachedDescendantProcesses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let pidFile = root.appendingPathComponent("pids.txt")
        let runner = root.appendingPathComponent("spawn_stubborn.py")
        let pythonCode = """
        import os, signal, subprocess, sys, time
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        # Spawn a detached child in its own session that ignores both SIGHUP and SIGTERM.
        detached = subprocess.Popen(
            [sys.executable, "-c",
             "import signal, time; signal.signal(signal.SIGHUP, signal.SIG_IGN); signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"],
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        with open(sys.argv[1], "w") as fh:
            fh.write(f"{os.getpid()}\\n{detached.pid}\\n")
        sys.stdout.write("STUBBORN_READY\\n")
        sys.stdout.flush()
        time.sleep(60)
        """
        try pythonCode.write(to: runner, atomically: true, encoding: .utf8)

        let session = try PTYSession(shell: "/bin/zsh", directory: root.path, columns: 80, rows: 24, arguments: ["-f"])
        let ready = expectation(description: "stubborn agent and detached child started")
        var output = Data()
        var readyFulfilled = false
        session.onOutput = { chunk in
            output.append(chunk)
            if !readyFulfilled, String(decoding: output, as: UTF8.self).contains("STUBBORN_READY") {
                readyFulfilled = true
                ready.fulfill()
            }
        }
        session.send(Data("/usr/bin/python3 '\(runner.path)' '\(pidFile.path)'\n".utf8))
        wait(for: [ready], timeout: 8)
        session.onOutput = nil

        let pidLines = try String(contentsOf: pidFile, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
        XCTAssertEqual(pidLines.count, 2)
        let fgPID = pidLines[0]
        let detachedPID = pidLines[1]
        XCTAssertEqual(kill(fgPID, 0), 0, "Foreground child should be alive before stop()")
        XCTAssertEqual(kill(detachedPID, 0), 0, "Detached child should be alive before stop()")

        session.stop()

        // Wait up to 4 seconds for grace period (1s) + SIGKILL escalation to reap both survivors.
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            let fgAlive = kill(fgPID, 0) == 0
            let detachedAlive = kill(detachedPID, 0) == 0
            if !fgAlive && !detachedAlive { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        let fgStillAlive = kill(fgPID, 0) == 0
        let detachedStillAlive = kill(detachedPID, 0) == 0
        if fgStillAlive { _ = kill(fgPID, SIGKILL) }
        if detachedStillAlive { _ = kill(detachedPID, SIGKILL) }
        XCTAssertFalse(fgStillAlive, "SIGHUP-ignoring foreground child survived PTYSession.stop()")
        XCTAssertFalse(detachedStillAlive, "Detached SIGHUP/SIGTERM-ignoring descendant survived PTYSession.stop()")
    }

    func testPTYImmediatelyReportsTargetWorkingDirectoryRespectsOverridesAndResetsSignals() throws {
        let rawDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pty-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
        let dir = rawDir.resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let previousSigterm = signal(SIGTERM, SIG_IGN)
        defer { _ = signal(SIGTERM, previousSigterm) }

        let session = try PTYSession(
            shell: "/bin/sh",
            directory: dir.path,
            columns: 80,
            rows: 24,
            environment: ["LANG": "fr_FR.UTF-8", "TERM": "dumb"],
            arguments: ["-c", "printf 'PWD=%s|LANG=%s|TERM=%s|SHELL=%s|' \"$PWD\" \"$LANG\" \"$TERM\" \"$SHELL\"; /usr/bin/python3 -c 'import signal; print(int(signal.getsignal(signal.SIGTERM) == signal.SIG_DFL))'"]
        )
        // Immediately after init, workingDirectory must already reflect `dir` (not parent CWD).
        let immediateCWD = session.workingDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        XCTAssertEqual(immediateCWD, dir.path)

        let done = expectation(description: "probe exited")
        var output = Data()
        session.onOutput = { output.append($0) }
        session.onExit = { status in
            XCTAssertEqual(status, 0)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        let text = String(decoding: output, as: UTF8.self)
        let reportedPWD = text.split(separator: "|").first.map { String($0.dropFirst("PWD=".count)) } ?? ""
        XCTAssertEqual(URL(fileURLWithPath: reportedPWD).resolvingSymlinksInPath().path, dir.path, text)
        XCTAssertTrue(text.contains("LANG=fr_FR.UTF-8|"), text)
        XCTAssertTrue(text.contains("TERM=dumb|"), text)
        XCTAssertFalse(text.contains("SHELL=/bin/sh|"), "explicit command should preserve user SHELL instead of overwriting with executable")
        XCTAssertTrue(text.contains("|1"), "SIGTERM must be reset to SIG_DFL inside PTY child: \(text)")
    }

    private final class WeakSession {
        weak var value: PTYSession?
        init(_ session: PTYSession) { value = session }
    }

    private func withEnvironment<T>(_ values: [String: String?], perform: () throws -> T) rethrows -> T {
        let saved = values.map { key, _ in (key, getenv(key).map { String(cString: $0) }) }
        func apply(_ key: String, _ value: String?) {
            if let value { setenv(key, value, 1) }
            else { unsetenv(key) }
        }
        defer { for (key, value) in saved { apply(key, value) } }
        for (key, value) in values { apply(key, value) }
        return try perform()
    }

    private func makeScript(_ source: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("probe")
        try source.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

}
