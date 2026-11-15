import Foundation
import XCTest
@testable import Termia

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
}
