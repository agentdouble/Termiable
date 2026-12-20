import Foundation
import XCTest
@testable import SpacesModule
import AppUI
import RemoteSSH
import AgentsCore
import TerminalModule
import CodeToolsModule
import ChatableModule
import BrowserModel

final class GitWorktreeTests: XCTestCase {
    func testIsolatedCopiesHaveIndependentBranchesAndLeaveLocalChangesUntouched() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Dépôt avec espaces", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try git(["init", "-b", "dev"], in: source)
        try "committed".write(to: source.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: source)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "Initial"], in: source)
        try "local changes".write(to: source.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try "local only".write(to: source.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let previousStatus = try git(["status", "--porcelain"], in: source)
        let projectID = UUID()
        let first = try GitWorktree.create(projectPath: source.path, projectID: projectID,
                                           sessionID: UUID(), under: root.appendingPathComponent("copies"))
        let second = try GitWorktree.create(projectPath: source.path, projectID: projectID,
                                            sessionID: UUID(), under: root.appendingPathComponent("copies"))
        XCTAssertTrue(first.sourceHasChanges)
        XCTAssertNotEqual(first.workspace.branch, second.workspace.branch)
        XCTAssertNotEqual(first.workspace.path, second.workspace.path)
        let copy = URL(fileURLWithPath: first.workspace.path)
        XCTAssertEqual(try String(contentsOf: copy.appendingPathComponent("file.txt"), encoding: .utf8), "committed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathComponent(".env").path))
        try "agent changes".write(to: copy.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try String(contentsOf: source.appendingPathComponent("file.txt"), encoding: .utf8), "local changes")
        XCTAssertEqual(try git(["status", "--porcelain"], in: source), previousStatus)
        XCTAssertEqual(try git(["branch", "--show-current"], in: source), "dev")
        XCTAssertEqual(try git(["branch", "--show-current"], in: copy), first.workspace.branch)

        let project = WorkspaceProject(path: source.path)
        let record = SessionRecord(title: "Isolated Terminal", workspace: first.workspace)
        let saved = try JSONEncoder().encode(record)
        let restored = try JSONDecoder().decode(SessionRecord.self, from: saved)
        XCTAssertEqual(restored.workspace, first.workspace)
        XCTAssertEqual(restored.workingDirectory(in: project), copy.path)
        XCTAssertEqual(WorkspaceSession(record: restored, project: project, appearance: TerminalAppearance()).workingDirectory, copy.path)
        XCTAssertEqual(SessionRecord(title: "Terminal").workingDirectory(in: project), source.path)
    }

    func testProjectInsideRepositoryKeepsItsRelativeWorkingFolder() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("repository")
        let nested = source.appendingPathComponent("apps/mon app")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try git(["init", "-b", "dev"], in: source)
        try "hello".write(to: nested.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: source)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "Initial"], in: source)
        let copy = try GitWorktree.create(projectPath: nested.path, projectID: UUID(), sessionID: UUID(),
                                          under: root.appendingPathComponent("copies"))
        XCTAssertFalse(copy.sourceHasChanges)
        XCTAssertTrue(copy.workspace.path.hasSuffix("/repository/apps/mon app"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.workspace.path + "/main.txt"))
    }

    func testNonGitAndUncommittedRepositoriesFailWithoutCreatingASessionFolder() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("copies")
        XCTAssertThrowsError(try GitWorktree.create(projectPath: root.path, projectID: UUID(),
                                                   sessionID: UUID(), under: destination))
        try git(["init", "-b", "dev"], in: root)
        XCTAssertThrowsError(try GitWorktree.create(projectPath: root.path, projectID: UUID(),
                                                   sessionID: UUID(), under: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Termish.WorktreeTests.\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard process.terminationStatus == 0 else { throw GitWorktree.Failure(message: text) }
        return text
    }
}
