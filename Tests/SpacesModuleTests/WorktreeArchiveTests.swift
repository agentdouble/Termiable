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

final class WorktreeArchiveTests: XCTestCase {
    func testArchiveAndEmptyPreserveDirtyFilesUntilConfirmationAndKeepGitBranches() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let (entry, original) = try fixture.worktree()
        try "agent edits".write(to: original.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        try "not committed".write(to: original.appendingPathComponent("untracked"), atomically: true, encoding: .utf8)
        try "local environment".write(to: original.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let other = try fixture.worktree().1
        let archive = WorktreeArchive(root: fixture.root.appendingPathComponent("Archives"))
        let info = archive.inspect(entry, references: [])
        XCTAssertNil(info.issue)
        XCTAssertTrue(info.canRemove && info.hasChanges)
        XCTAssertGreaterThan(info.bytes, 0)
        let moved = URL(fileURLWithPath: info.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        for (name, value) in [("tracked", "agent edits"), ("untracked", "not committed"), (".env", "local environment")] {
            XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent(name), encoding: .utf8), value)
        }
        XCTAssertEqual(try GitWorktree.git(["branch", "--show-current"], in: moved.path), entry.workspace.branch)
        XCTAssertTrue(try GitWorktree.git(["worktree", "list", "--porcelain"], in: fixture.source.path).contains(moved.path))
        XCTAssertNil(archive.inspect(entry, references: []).issue, "Refreshing an existing archive is idempotent")
        try archive.remove(entry, references: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(try String(contentsOf: fixture.source.appendingPathComponent("tracked"), encoding: .utf8), "initial")
        XCTAssertFalse(try GitWorktree.git(["worktree", "list", "--porcelain"], in: fixture.source.path).contains(moved.path))
        XCTAssertEqual(try GitWorktree.git(["rev-parse", "refs/heads/" + entry.workspace.branch], in: fixture.source.path), entry.workspace.baseCommit)
        try archive.remove(entry, references: []) // A retry after an interrupted metadata save is harmless.
    }

    func testOpenProjectsAndTerminalsBlockMovingAndEmptyingTheirWorktree() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let (entry, original) = try fixture.worktree()
        let archive = WorktreeArchive(root: fixture.root.appendingPathComponent("Archives"))
        let used = [ArchiveReference(path: original.appendingPathComponent("nested").path, connectionID: nil)]
        XCTAssertNotNil(archive.inspect(entry, references: used).issue)
        XCTAssertThrowsError(try archive.remove(entry, references: used))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        let moved = archive.inspect(entry, references: [])
        XCTAssertNil(moved.issue)
        let archiveUsed = [ArchiveReference(path: moved.path, connectionID: nil)]
        XCTAssertThrowsError(try archive.remove(entry, references: archiveUsed))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }

    func testFailedMoveIsRetainedAndRetriedAndSymlinkCannotEscapeTheArchive() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let (entry, original) = try fixture.worktree()
        let archive = WorktreeArchive(root: fixture.root.appendingPathComponent("Archives"))
        try GitWorktree.git(["worktree", "lock", "--", original.path], in: fixture.source.path)
        let failed = archive.inspect(entry, references: [])
        XCTAssertNotNil(failed.issue)
        XCTAssertFalse(failed.canRemove)
        XCTAssertThrowsError(try archive.remove(entry, references: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        try GitWorktree.git(["worktree", "unlock", "--", original.path], in: fixture.source.path)
        let moved = archive.inspect(entry, references: [])
        XCTAssertNil(moved.issue)
        try archive.remove(entry, references: [])
        let destination = entry.destination(under: archive.root)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: fixture.source)
        XCTAssertFalse(archive.inspect(entry, references: []).canRemove)
        XCTAssertThrowsError(try archive.remove(entry, references: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("tracked").path))
    }

    func testArchiveEntriesSurviveReloadAndOldDocumentsDefaultToEmptyArchives() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let entry = try fixture.worktree().0
        var document = WorkspaceDocument()
        document.archivedWorktrees = [entry]
        let store = WorkspaceStore(url: fixture.root.appendingPathComponent("workspace.json"))
        try store.save(document)
        XCTAssertEqual(try store.load().archivedWorktrees, [entry])
        let old = Data("{\"projects\":[],\"spaces\":[]}".utf8)
        XCTAssertTrue(try JSONDecoder().decode(WorkspaceDocument.self, from: old).archivedWorktrees.isEmpty)
    }

    func testRemoteArchiveScriptOnLocalFixturesPreservesFilesAndRejectsActivePaths() throws {
        let fixture = try ArchiveFixture()
        defer { fixture.cleanUp() }
        let connection = UUID()
        let copies = fixture.root.appendingPathComponent(".local/share/termish/worktrees")
        let created = try GitWorktree.create(projectPath: fixture.source.path, projectID: UUID(), sessionID: UUID(), under: copies)
        let entry = ArchivedWorktree(id: UUID(), name: "Remote fixture", workspace: created.workspace,
                                    connectionID: connection, archivedAt: Date())
        let original = URL(fileURLWithPath: entry.workspace.rootPath)
        try "remote edits".write(to: original.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        let dest = entry.destination(under: fixture.root).path
        func run(_ action: String, references: [String] = [], destination: String? = nil) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["source": original.path, "destination": destination ?? dest,
                "branch": entry.workspace.branch, "id": entry.id.uuidString, "references": references, "action": action])
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            let script = RemoteWorktreeArchive.script
                .replacingOccurrences(of: "os.path.expanduser('~/.local/share/termish/archives')",
                                      with: "os.path.join(os.environ['MIMPLI_TEST_HOME'], '.local/share/termish/archives')")
            process.arguments = ["python3", "-c", script, String(decoding: data, as: UTF8.self)]
            var env = ProcessInfo.processInfo.environment; env["MIMPLI_TEST_HOME"] = fixture.root.path; process.environment = env
            let output = Pipe(); process.standardOutput = output; process.standardError = output
            try process.run()
            let result = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RemoteFailure(String(decoding: result, as: UTF8.self)) }
            return try JSONSerialization.jsonObject(with: result) as! [String: Any]
        }
        XCTAssertThrowsError(try run("archive", references: [original.path]))
        XCTAssertThrowsError(try run("archive", destination: fixture.source.path))
        let info = try run("archive")
        XCTAssertEqual(info["dirty"] as? Bool, true)
        XCTAssertEqual(info["path"] as? String, dest)
        XCTAssertEqual(try String(contentsOfFile: dest + "/tracked", encoding: .utf8), "remote edits")
        XCTAssertThrowsError(try run("remove", references: [dest]))
        _ = try run("remove")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest))
        XCTAssertEqual(try GitWorktree.git(["rev-parse", "refs/heads/" + entry.workspace.branch], in: fixture.source.path), entry.workspace.baseCommit)
    }
}

struct ArchiveFixture {
    let root: URL
    let source: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Mimpli.Archives.\(UUID())").resolvingSymlinksInPath()
        source = root.appendingPathComponent("Dépot ' $ test")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try GitWorktree.git(["init", "-b", "dev"], in: source.path)
        try "initial".write(to: source.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        try ".env\n".write(to: source.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try GitWorktree.git(["add", "."], in: source.path)
        try GitWorktree.git(["-c", "commit.gpgsign=false", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Fixture"], in: source.path)
    }
    func worktree() throws -> (ArchivedWorktree, URL) {
        let id = UUID()
        let creation = try GitWorktree.create(projectPath: source.path, projectID: UUID(), sessionID: id,
                                              under: root.appendingPathComponent("Worktrees"))
        return (ArchivedWorktree(id: id, name: "Fixture", workspace: creation.workspace, connectionID: nil, archivedAt: Date()),
                URL(fileURLWithPath: creation.workspace.rootPath))
    }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}
