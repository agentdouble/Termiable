import Foundation
import XCTest
@testable import Termia

final class SubprocessRunnerTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimpli-subprocess-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeExecutableScript(_ body: String, name: String = "script.sh", in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let content = "#!/bin/sh\n" + body + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Timeouts & SIGKILL Escalation

    func testTimeoutEscalatesToSigkillWhenChildIgnoresSigterm() throws {
        let start = Date()
        XCTAssertThrowsError(
            try SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "trap '' TERM; while :; do sleep 0.05; done"],
                timeout: 0.15,
                killGracePeriod: 0.15
            )
        ) { error in
            XCTAssertEqual(error as? SubprocessRunner.Failure, .timedOut(0.15))
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, 0.25)
        XCTAssertLessThan(elapsed, 2.0)
    }

    // MARK: - Output Bounds (Strict & Truncate Modes)

    func testStrictStdoutLimitFailsDeterministicallyWhenExceeded() throws {
        XCTAssertThrowsError(
            try SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "dd if=/dev/zero bs=4096 count=64 2>/dev/null"],
                timeout: 5,
                killGracePeriod: 0.15,
                maxStdoutBytes: 1024,
                stdoutOverflow: .fail
            )
        ) { error in
            XCTAssertEqual(error as? SubprocessRunner.Failure, .outputExceededLimit(stream: .stdout, limit: 1024))
        }
    }

    func testStrictOutputLimitAlwaysFailsWhenChildExitsImmediatelyAfterOverflow() throws {
        // 32 KiB fits inside the 64 KiB kernel pipe buffer, so the child can exit before the reader wakes.
        for iteration in 0..<25 {
            XCTAssertThrowsError(
                try SubprocessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "dd if=/dev/zero bs=4096 count=8 2>/dev/null"],
                    timeout: 5,
                    killGracePeriod: 0.15,
                    maxStdoutBytes: 512,
                    stdoutOverflow: .fail
                ),
                "Expected strict stdout overflow failure on iteration \(iteration)"
            ) { error in
                XCTAssertEqual(error as? SubprocessRunner.Failure, .outputExceededLimit(stream: .stdout, limit: 512))
            }
        }

        for iteration in 0..<15 {
            XCTAssertThrowsError(
                try SubprocessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "dd if=/dev/zero bs=4096 count=8 >&2 2>/dev/null"],
                    timeout: 5,
                    killGracePeriod: 0.15,
                    maxStderrBytes: 512,
                    stderrOverflow: .fail
                ),
                "Expected strict stderr overflow failure on iteration \(iteration)"
            ) { error in
                XCTAssertEqual(error as? SubprocessRunner.Failure, .outputExceededLimit(stream: .stderr, limit: 512))
            }
        }
    }

    func testExactStdoutLimitSucceedsWithoutTruncation() throws {
        let result = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=1 2>/dev/null"],
            timeout: 5,
            maxStdoutBytes: 1024,
            stdoutOverflow: .fail
        )
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(result.stdout.count, 1024)
        XCTAssertFalse(result.stdoutTruncated)
    }

    func testTruncateStdoutModeCapsBytesAndMarksTruncated() throws {
        let result = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; dd if=/dev/zero bs=4096 count=64 2>/dev/null"],
            timeout: 5,
            killGracePeriod: 0.15,
            maxStdoutBytes: 1500,
            stdoutOverflow: .truncate
        )
        XCTAssertEqual(result.stdout.count, 1500)
        XCTAssertTrue(result.stdoutTruncated)
    }

    func testOversizedStderrIsBoundedWithoutDeadlockingInTruncateAndStrictModes() throws {
        // Write > 256 KiB (well over the 64 KiB pipe buffer) to stderr while also writing to stdout.
        let truncatedResult = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null; printf 'ok'"],
            timeout: 5,
            killGracePeriod: 0.15,
            maxStdoutBytes: 1024,
            maxStderrBytes: 512,
            stdoutOverflow: .fail,
            stderrOverflow: .truncate
        )
        XCTAssertEqual(truncatedResult.terminationStatus, 0)
        XCTAssertEqual(String(decoding: truncatedResult.stdout, as: UTF8.self), "ok")
        XCTAssertEqual(truncatedResult.stderr.count, 512)
        XCTAssertTrue(truncatedResult.stderrTruncated)

        XCTAssertThrowsError(
            try SubprocessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null"],
                timeout: 5,
                killGracePeriod: 0.15,
                maxStderrBytes: 512,
                stderrOverflow: .fail
            )
        ) { error in
            XCTAssertEqual(error as? SubprocessRunner.Failure, .outputExceededLimit(stream: .stderr, limit: 512))
        }
    }

    // MARK: - Portable Git Resolution

    func testGitResolutionHonorsPathOrderSkipsInvalidEntriesAndFallsBack() throws {
        let root = try temporaryDirectory()
        let dirWithDirectoryNamedGit = root.appendingPathComponent("dir-entry", isDirectory: true)
        let dirWithNonExecutableGit = root.appendingPathComponent("non-exec", isDirectory: true)
        let dirFirstValid = root.appendingPathComponent("first-valid", isDirectory: true)
        let dirSecondValid = root.appendingPathComponent("second-valid", isDirectory: true)
        let emptyDir = root.appendingPathComponent("empty", isDirectory: true)

        for dir in [dirWithDirectoryNamedGit, dirWithNonExecutableGit, dirFirstValid, dirSecondValid, emptyDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 1. Directory named "git" must be skipped.
        try FileManager.default.createDirectory(
            at: dirWithDirectoryNamedGit.appendingPathComponent("git", isDirectory: true),
            withIntermediateDirectories: true
        )

        // 2. Regular non-executable file named "git" must be skipped.
        let nonExecGit = dirWithNonExecutableGit.appendingPathComponent("git")
        try "#!/bin/sh\necho nope\n".write(to: nonExecGit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecGit.path)

        // 3. Valid executables in order.
        let firstGit = try makeExecutableScript("echo first", name: "git", in: dirFirstValid)
        let secondGit = try makeExecutableScript("echo second", name: "git", in: dirSecondValid)

        let orderedPath = [
            dirWithDirectoryNamedGit.path,
            dirWithNonExecutableGit.path,
            dirFirstValid.path,
            dirSecondValid.path,
        ].joined(separator: ":")
        XCTAssertEqual(
            SubprocessRunner.gitExecutable(environment: ["PATH": orderedPath]).path,
            firstGit.path
        )

        let reversedValidPath = [dirSecondValid.path, dirFirstValid.path].joined(separator: ":")
        XCTAssertEqual(
            SubprocessRunner.gitExecutable(environment: ["PATH": reversedValidPath]).path,
            secondGit.path
        )

        // 4. Fallback to /usr/bin/git when PATH has no valid git executable.
        let invalidOnlyPath = [dirWithDirectoryNamedGit.path, dirWithNonExecutableGit.path, emptyDir.path].joined(separator: ":")
        XCTAssertEqual(
            SubprocessRunner.gitExecutable(environment: ["PATH": invalidOnlyPath]).path,
            "/usr/bin/git"
        )
        XCTAssertEqual(
            SubprocessRunner.gitExecutable(environment: [:]).path,
            "/usr/bin/git"
        )
    }

    // MARK: - Caller Error Mapping

    func testGitWorktreeMapsTimeoutOverflowNonZeroAndSanitizesEnv() throws {
        let root = try temporaryDirectory()

        let slowScript = try makeExecutableScript("trap '' TERM; while :; do sleep 0.05; done", name: "slow-git", in: root)
        XCTAssertThrowsError(
            try GitWorktree.runGit([], in: root.path, executableURL: slowScript, timeout: 0.15, killGracePeriod: 0.15)
        ) { error in
            guard let failure = error as? GitWorktree.Failure else {
                return XCTFail("Expected GitWorktree.Failure, got \(error)")
            }
            XCTAssertTrue(failure.message.localizedCaseInsensitiveContains("timed out"))
        }

        let noisyScript = try makeExecutableScript("dd if=/dev/zero bs=4096 count=8 2>/dev/null", name: "noisy-git", in: root)
        for iteration in 0..<10 {
            XCTAssertThrowsError(
                try GitWorktree.runGit([], in: root.path, executableURL: noisyScript, timeout: 5, killGracePeriod: 0.15, maxStdoutBytes: 512),
                "Expected GitWorktree overflow failure on iteration \(iteration)"
            ) { error in
                guard let failure = error as? GitWorktree.Failure else {
                    return XCTFail("Expected GitWorktree.Failure, got \(error)")
                }
                XCTAssertTrue(failure.message.localizedCaseInsensitiveContains("limit"))
            }
        }

        let silentFailScript = try makeExecutableScript("exit 1", name: "silent-fail-git", in: root)
        XCTAssertThrowsError(
            try GitWorktree.runGit([], in: root.path, executableURL: silentFailScript, timeout: 5)
        ) { error in
            guard let failure = error as? GitWorktree.Failure else {
                return XCTFail("Expected GitWorktree.Failure, got \(error)")
            }
            XCTAssertEqual(failure.message, "Git could not create the isolated workspace.")
        }

        let envScript = try makeExecutableScript("printf '%s|%s' \"${GIT_DIR:-unset}\" \"${GIT_TERMINAL_PROMPT:-unset}\"", name: "env-git", in: root)
        let output = try GitWorktree.runGit([], in: root.path, executableURL: envScript, timeout: 5)
        XCTAssertEqual(output, "unset|0")
    }

    func testGitDiffServiceMapsTimeoutTruncatesStdoutAndBoundsStderr() throws {
        let root = try temporaryDirectory()
        let service = GitDiffService(connection: nil)

        let slowScript = try makeExecutableScript("trap '' TERM; while :; do sleep 0.05; done", name: "slow-diff", in: root)
        XCTAssertThrowsError(
            try service.runGit([], in: root.path, executableURL: slowScript, timeout: 0.15, killGracePeriod: 0.15)
        ) { error in
            guard let failure = error as? GitDiffService.Failure else {
                return XCTFail("Expected GitDiffService.Failure, got \(error)")
            }
            XCTAssertTrue(failure.message.localizedCaseInsensitiveContains("timed out"))
        }

        let bigOutputScript = try makeExecutableScript("dd if=/dev/zero bs=4096 count=32 2>/dev/null", name: "big-diff", in: root)
        let truncated = try service.runGit([], in: root.path, maxBytes: 1024, executableURL: bigOutputScript, timeout: 5, killGracePeriod: 0.15)
        XCTAssertTrue(truncated.truncated)
        XCTAssertEqual(truncated.data.count, 1024)

        let bigStderrScript = try makeExecutableScript("dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null; printf 'diff-ok'", name: "big-err", in: root)
        let boundedErr = try service.runGit([], in: root.path, maxBytes: 1024, executableURL: bigStderrScript, timeout: 5, maxErrorBytes: 256)
        XCTAssertFalse(boundedErr.truncated)
        XCTAssertEqual(boundedErr.text, "diff-ok")

        let failScript = try makeExecutableScript("printf 'bad ref\\n' >&2; exit 128", name: "fail-diff", in: root)
        XCTAssertThrowsError(
            try service.runGit([], in: root.path, executableURL: failScript, timeout: 5)
        ) { error in
            guard let failure = error as? GitDiffService.Failure else {
                return XCTFail("Expected GitDiffService.Failure, got \(error)")
            }
            XCTAssertEqual(failure.message, "bad ref")
        }

        let locksScript = try makeExecutableScript("printf '%s' \"${GIT_OPTIONAL_LOCKS:-unset}\"", name: "locks-git", in: root)
        XCTAssertEqual(try service.runGit([], in: root.path, allowOptionalLocks: false, executableURL: locksScript).text, "0")
        XCTAssertEqual(try service.runGit([], in: root.path, allowOptionalLocks: true, executableURL: locksScript).text, "unset")
    }

    func testRemoteExecutionMapsTimeoutOverflowNonZeroAndHandlesTempInput() throws {
        let root = try temporaryDirectory()

        let slowScript = try makeExecutableScript("trap '' TERM; while :; do sleep 0.05; done", name: "slow-ssh", in: root)
        XCTAssertThrowsError(
            try RemoteExecution.runProcess(executableURL: slowScript, arguments: [], timeout: 0.15, killGracePeriod: 0.15)
        ) { error in
            guard let failure = error as? RemoteFailure else {
                return XCTFail("Expected RemoteFailure, got \(error)")
            }
            XCTAssertEqual(failure.errorDescription, "The SSH request timed out. Check that the machine is online.")
        }

        let noisyScript = try makeExecutableScript("dd if=/dev/zero bs=4096 count=8 2>/dev/null", name: "noisy-ssh", in: root)
        for iteration in 0..<10 {
            XCTAssertThrowsError(
                try RemoteExecution.runProcess(executableURL: noisyScript, arguments: [], timeout: 5, killGracePeriod: 0.15, maxStdoutBytes: 512),
                "Expected RemoteExecution overflow failure on iteration \(iteration)"
            ) { error in
                guard let failure = error as? RemoteFailure else {
                    return XCTFail("Expected RemoteFailure, got \(error)")
                }
                XCTAssertEqual(failure.errorDescription, "The remote command output exceeded the size limit.")
            }
        }

        let failScript = try makeExecutableScript("exit 255", name: "fail-ssh", in: root)
        XCTAssertThrowsError(
            try RemoteExecution.runProcess(executableURL: failScript, arguments: [], timeout: 5)
        ) { error in
            guard let failure = error as? RemoteFailure else {
                return XCTFail("Expected RemoteFailure, got \(error)")
            }
            XCTAssertEqual(failure.errorDescription, "The remote command failed (255).")
        }

        // Verify temporary-file standardInput forwarding works and leaves no temp file behind.
        let tempDir = FileManager.default.temporaryDirectory
        let beforeFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? [])
        let echoScript = try makeExecutableScript("cat", name: "cat-ssh", in: root)
        let payload = Data("hello-over-stdin".utf8)
        let echoed = try RemoteExecution.runProcess(executableURL: echoScript, arguments: [], timeout: 5, input: payload)
        XCTAssertEqual(echoed, payload)
        let afterFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? [])
        let leaked = afterFiles.subtracting(beforeFiles).filter { $0.hasPrefix("mimpli-ssh-") }
        XCTAssertTrue(leaked.isEmpty, "Temporary SSH input files leaked: \(leaked)")
    }

    // MARK: - Resource Cleanup & Deallocation

    func testProcessAndControllerDeallocateAcrossExitPaths() throws {
        func assertDeallocates(
            label: String,
            file: StaticString = #filePath,
            line: UInt = #line,
            run: ((_ onResourcesCreated: @escaping (Process, AnyObject, Pipe, Pipe) -> Void) throws -> Void)
        ) rethrows {
            weak var weakProcess: Process?
            weak var weakController: AnyObject?
            weak var weakOutPipe: Pipe?
            weak var weakErrPipe: Pipe?

            try autoreleasepool {
                try run { process, controller, outPipe, errPipe in
                    weakProcess = process
                    weakController = controller
                    weakOutPipe = outPipe
                    weakErrPipe = errPipe
                }
            }

            let deadline = Date().addingTimeInterval(1.0)
            while (weakProcess != nil || weakController != nil || weakOutPipe != nil || weakErrPipe != nil) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }

            XCTAssertNil(weakProcess, "Process leaked on \(label) path", file: file, line: line)
            XCTAssertNil(weakController, "ProcessController leaked on \(label) path", file: file, line: line)
            XCTAssertNil(weakOutPipe, "stdout Pipe leaked on \(label) path", file: file, line: line)
            XCTAssertNil(weakErrPipe, "stderr Pipe leaked on \(label) path", file: file, line: line)
        }

        // 1. Normal exit
        try assertDeallocates(label: "normal exit") { observe in
            let result = try SubprocessRunner.runInternal(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 'ok'"],
                timeout: 5,
                onResourcesCreated: observe
            )
            XCTAssertEqual(result.terminationStatus, 0)
        }

        // 2. Timeout with SIGKILL escalation
        try assertDeallocates(label: "timeout") { observe in
            XCTAssertThrowsError(
                try SubprocessRunner.runInternal(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "trap '' TERM; while :; do sleep 0.05; done"],
                    timeout: 0.1,
                    killGracePeriod: 0.1,
                    onResourcesCreated: observe
                )
            ) { error in
                XCTAssertEqual(error as? SubprocessRunner.Failure, .timedOut(0.1))
            }
        }

        // 3. Strict overflow failure
        try assertDeallocates(label: "overflow") { observe in
            XCTAssertThrowsError(
                try SubprocessRunner.runInternal(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "dd if=/dev/zero bs=4096 count=8 2>/dev/null"],
                    timeout: 5,
                    killGracePeriod: 0.1,
                    maxStdoutBytes: 256,
                    stdoutOverflow: .fail,
                    onResourcesCreated: observe
                )
            ) { error in
                XCTAssertEqual(error as? SubprocessRunner.Failure, .outputExceededLimit(stream: .stdout, limit: 256))
            }
        }

        // 4. Launch failure
        try assertDeallocates(label: "launch failure") { observe in
            XCTAssertThrowsError(
                try SubprocessRunner.runInternal(
                    executableURL: URL(fileURLWithPath: "/nonexistent/mimpli-missing-binary"),
                    arguments: [],
                    timeout: 5,
                    onResourcesCreated: observe
                )
            ) { error in
                guard case .launchFailed? = error as? SubprocessRunner.Failure else {
                    return XCTFail("Expected launchFailed, got \(error)")
                }
            }
        }
    }

    func testNormallyExitingProcessWithDescendantHoldingStdoutDoesNotHang() throws {
        let started = Date()
        let result = try SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'parent-done'; (sleep 10) &"],
            timeout: 0.4,
            killGracePeriod: 0.1
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "parent-done")
        XCTAssertLessThan(elapsed, 2.0)
    }
}
