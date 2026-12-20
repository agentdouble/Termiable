import Foundation
import XCTest
@testable import AgentsCore
import AppUI

final class UsageCommandTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-usage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func command(_ url: URL, _ body: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    func testFinderPathSkipsTheBundledWrapperAndUsesTheRealInstallation() throws {
        let root = try root()
        let wrappers = root.appendingPathComponent("Mimpli.app/Contents/Resources/AgentCommands")
        let wrapper = wrappers.appendingPathComponent("mimpli-codex")
        try command(wrapper, "exit 127")
        try FileManager.default.createSymbolicLink(at: wrappers.appendingPathComponent("codex"), withDestinationURL: wrapper)
        let real = root.appendingPathComponent(".local/bin/codex")
        try command(real, "printf '%s\\n' '{\"id\":2,\"result\":{\"rateLimits\":{\"primary\":{\"usedPercent\":27,\"windowDurationMins\":10080}}}}'")
        let selected = try XCTUnwrap(UsageCommand.executable(named: "codex",
            environment: ["PATH": wrappers.path + ":/usr/bin:/bin"], home: root, bundledCommands: wrappers))
        XCTAssertEqual(selected.path, real.path)
        let result = try UsageCommand.run(selected, arguments: ["app-server"], responseID: 2)
        XCTAssertEqual(try AgentUsageSnapshot.codex(result).remainingPercent(), 73)
    }
    func testAnAliasIntoTheBundleIsAlsoSkippedAndCustomRealCliKeepsPriority() throws {
        let root = try root()
        let wrappers = root.appendingPathComponent("AgentCommands")
        let wrapper = wrappers.appendingPathComponent("mimpli-codex")
        try command(wrapper, "exit 127")
        let aliases = root.appendingPathComponent("aliases")
        try FileManager.default.createDirectory(at: aliases, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: aliases.appendingPathComponent("codex"), withDestinationURL: wrapper)
        let custom = root.appendingPathComponent("custom/codex")
        try command(custom, "exit 0")
        XCTAssertEqual(UsageCommand.executable(named: "codex", environment: ["PATH": aliases.path + ":" + custom.deletingLastPathComponent().path],
            home: root, bundledCommands: wrappers)?.path, custom.path)
    }
    func testEarlyFailureAndMissingResponseAreDifferentFromADeadline() throws {
        let root = try root()
        let failing = root.appendingPathComponent("failure")
        try command(failing, "exit 127")
        XCTAssertThrowsError(try UsageCommand.run(failing, arguments: [], responseID: 2)) {
            guard case AgentUsageError.commandFailed(127) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        let missing = root.appendingPathComponent("missing")
        try command(missing, "printf '%s\\n' '{\"id\":1,\"result\":{}}'")
        XCTAssertThrowsError(try UsageCommand.run(missing, arguments: [], responseID: 2)) {
            guard case AgentUsageError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        let slow = root.appendingPathComponent("slow")
        try command(slow, "exec /bin/sleep 3")
        XCTAssertThrowsError(try UsageCommand.run(slow, arguments: [], timeout: 0.05)) {
            guard case AgentUsageError.timedOut = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }
    func testAgyLoaderVerifiesVersionDisablesAutoUpdateAndSkipsBundledWrapper() throws {
        let root = try root()
        let wrappers = root.appendingPathComponent("Mimpli.app/Contents/Resources/AgentCommands")
        let wrapper = wrappers.appendingPathComponent("mimpli-agy")
        try command(wrapper, "exit 127")
        try FileManager.default.createSymbolicLink(at: wrappers.appendingPathComponent("agy"), withDestinationURL: wrapper)
        let real = root.appendingPathComponent(".local/bin/agy")
        try command(real, """
        if [ "$AGY_CLI_DISABLE_AUTO_UPDATE" != "true" ]; then exit 42; fi
        if [ "$1" = "--version" ]; then printf '1.5.18\\n'; exit 0; fi
        if [ "$1" = "-p" ] && [ "$2" = "/usage" ] && [ "$3" = "--output-format" ] && [ "$4" = "json" ]; then
            printf '%s\\n' '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.74,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}'
            exit 0
        fi
        exit 99
        """)
        let selected = try XCTUnwrap(UsageCommand.executable(named: "agy",
            environment: ["PATH": wrappers.path + ":/usr/bin:/bin"], home: root, bundledCommands: wrappers))
        XCTAssertEqual(selected.path, real.path)
        let snapshot = try AgentUsageSource.loadAgy(selected, timeout: 10)
        XCTAssertEqual(snapshot.remainingPercent(), 74)
    }
    func testAgyLoaderRejectsOldCliWithoutRunningPrintMode() throws {
        let root = try root()
        let sentinel = root.appendingPathComponent("print-ran")
        let outdated = root.appendingPathComponent("agy-old")
        try command(outdated, """
        if [ "$1" = "--version" ]; then printf '1.1.10\\n'; exit 0; fi
        touch "\(sentinel.path)"
        exit 0
        """)
        XCTAssertThrowsError(try AgentUsageSource.loadAgy(outdated, timeout: 10)) {
            guard case AgentUsageError.outdatedCLI(.agy) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    }
    func testAgyLoaderAbortsPromptlyOnSignInPromptAndBlocksBrowserLaunch() throws {
        let root = try root()
        let openStatus = root.appendingPathComponent("open-status")
        let unauth = root.appendingPathComponent("agy-unauth")
        try command(unauth, """
        if [ "$1" = "--version" ]; then printf '1.5.18\\n'; exit 0; fi
        open https://accounts.google.com/o/oauth2/auth
        printf '%s' "$?" > "\(openStatus.path)"
        printf 'Authentication required. Please visit the URL to log in:\\n' >&2
        exec /bin/sleep 5
        """)
        let started = Date()
        XCTAssertThrowsError(try AgentUsageSource.loadAgy(unauth, timeout: 10)) {
            guard case AgentUsageError.signIn(.agy) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(try String(contentsOf: openStatus, encoding: .utf8), "1")
    }

    func testEarlyReturnResponseTerminatesStubbornChildWithoutCrash() throws {
        let root = try root()
        let pidFile = root.appendingPathComponent("child.pid")
        let server = root.appendingPathComponent("fake-server")
        try command(server, """
        echo $$ > "\(pidFile.path)"
        trap '' TERM
        printf '{"id":2,"result":{"ok":true}}\\n'
        exec /bin/sleep 15
        """)
        let result = try UsageCommand.run(server, arguments: [], responseID: 2, timeout: 5) { _ in nil }
        XCTAssertTrue(String(decoding: result, as: UTF8.self).contains("\"id\":2"))
        // SIGTERM -> SIGKILL escalation via ProcessTreeTerminator must kill the trapped child.
        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText))
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && kill(pid, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertNotEqual(kill(pid, 0), 0, "Trapped early-return subprocess should have been escalated to SIGKILL")
    }
}
